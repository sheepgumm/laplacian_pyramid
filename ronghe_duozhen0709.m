% =========================================================================
% 16-bit 大端多帧序列曝光图像融合 - 稳健修正版
% 适用场景：14-bit 有效数据，短/长积分 HDR 融合，多帧流式读写
%
% 主要修正：
% 1) 全流程使用 valid_bits 对应的 max_dn 做归一化，不再把 14-bit 数据除以 65535。
% 2) 饱和切换阈值改为保守值，避免短积分过早大面积介入。
% 3) 高频融合改为“权重融合 + 仅强饱和区短积分接管”，避免白斑、假纹理和噪声放大。
% 4) 自动估计短/长积分曝光响应比例，但做上限限制和平滑，避免补偿过头。
% 5) 序列 tone mapping 使用时间平滑，减少多帧闪烁。
% =========================================================================

clear; clc; close all;

%% 0. 工程配置 ------------------------------------------------------------
raw_w = 640;                 % 每帧原始宽度。如果每行有辅助数据，应改成实际每行总 uint16 数
raw_h = 512;                 % 每帧原始高度
img_w = 640;                 % 有效图像宽度
img_h = 512;                 % 有效图像高度
valid_bits = 14;             % 探测器有效位深
max_dn = double(2^valid_bits - 1);

% ----------------- 融合核心参数：建议先不要乱改 -----------------
sat_thresh  = 0.92;          % 长积分接近饱和才切短积分。14-bit 下约 15072 DN
trans_width = 0.04;          % 权重过渡宽度。越小切换越硬，越大越平滑

level = 5;                   % 金字塔层数
r_gf = 15;                   % Guided Filter 邻域尺寸
eps_gf = 0.01;               % Guided Filter 平滑强度

% 高频细节增强。先用保守值，确认无白斑/假边后再轻微加大。
detail_gain = [1.00, 1.00, 1.00, 1.00, 1.00];

% 仅在长积分权重非常低时，认为长积分高频可能受饱和/眩光污染
glare_cut = 0.10;

% 自动曝光比例补偿。若你发现亮区切到短积分后偏暗，可保持 true。
% 若你发现亮区被补成白块，可先改成 false。
use_auto_exp_ratio = true;
exp_ratio_min = 1.0;
exp_ratio_max = 8.0;         % 保守上限。真实曝光比很大时，可逐步加到 12/16
exp_ratio_smooth_alpha = 0.90;
exp_ratio_state = 1.0;

% 序列显示/保存用 tone mapping 参数
gamma_value = 0.70;
tone_low_prc = 0.05;
tone_high_prc = 99.90;
tone_smooth_alpha = 0.90;
tone_low_state = NaN;
tone_high_state = NaN;

% 标定平均帧数：如果标定文件只有 1 帧，程序会自动只用读到的帧
calib_avg_frames_default = 16;

%% 1. 选择标定文件与待融合文件 ------------------------------------------
disp('=== 第一阶段：读取两点法标定(黑体)数据 ===');
[file_calib_low, path_calib_low] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, ...
    '1. 请选择【低温黑体】本底数据');
if isequal(file_calib_low, 0), return; end

[file_calib_high, path_calib_high] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, ...
    '2. 请选择【高温黑体】本底数据', path_calib_low);
if isequal(file_calib_high, 0), return; end

disp('=== 第二阶段：读取待融合的多帧高动态场景数据 ===');
[file_short, path_short] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, ...
    '3. 请选择【短积分场景序列】裸数据', path_calib_high);
if isequal(file_short, 0), return; end

[file_long, path_long] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, ...
    '4. 请选择【长积分场景序列】裸数据', path_short);
if isequal(file_long, 0), return; end

% 处理参数输入
prompt = {'请输入要处理融合的总帧数:', '请输入黑体标定平均帧数:'};
dlgtitle = '多帧序列处理设置';
dims = [1 45];
definput = {'10', num2str(calib_avg_frames_default)};
answer = inputdlg(prompt, dlgtitle, dims, definput);
if isempty(answer), return; end

num_frames = round(str2double(answer{1}));
calib_avg_frames = round(str2double(answer{2}));

if isnan(num_frames) || num_frames <= 0
    error('处理帧数必须是正整数。');
end
if isnan(calib_avg_frames) || calib_avg_frames <= 0
    calib_avg_frames = calib_avg_frames_default;
end

% 输出路径
[save_name, save_path] = uiputfile({'*.bin', '二进制裸数据文件 (*.bin)'}, ...
    '5. 保存最终 16-bit HDR 大端序列', fullfile(path_long, 'HDR_Sequence_16bit_safe.bin'));
if isequal(save_name, 0), return; end

out_16bit_path = fullfile(save_path, save_name);
[~, base_name, ~] = fileparts(save_name);
out_64bit_path = fullfile(save_path, [base_name, '_64bit_HDR_Float.bin']);

%% 2. 前端 NUC 校正与物理盲元提取 ---------------------------------------
disp('=> 正在读取黑体平均帧，用于盲元标定与 NUC 参数计算...');

calib_low_path  = fullfile(path_calib_low,  file_calib_low);
calib_high_path = fullfile(path_calib_high, file_calib_high);

img_calib_low  = load_average_frames(calib_low_path,  raw_w, raw_h, img_w, img_h, calib_avg_frames);
img_calib_high = load_average_frames(calib_high_path, raw_w, raw_h, img_w, img_h, calib_avg_frames);

[~, ~, blind_mask] = detect_dead_and_overheated_pixels( ...
    img_calib_low, img_calib_high, valid_bits, 0.15, 0.90);

[K, B, bad_response] = compute_kb_two_point( ...
    img_calib_low, img_calib_high, 1.0, 0.2, 5.0, -20000, 20000);

blind_mask = blind_mask | bad_response;
[K2, B2] = interpolate_bad_pixels(K, B, blind_mask, 4);

fprintf('=> NUC 参数计算完毕。盲元/坏响应像元比例：%.4f%%\n', 100 * mean(blind_mask(:)));
disp('=> 准备启动流式多帧融合...');

%% 3. 打开输入输出文件 ---------------------------------------------------
fid_short = fopen(fullfile(path_short, file_short), 'r', 'b');
fid_long  = fopen(fullfile(path_long,  file_long),  'r', 'b');
fid_out16 = fopen(out_16bit_path, 'w', 'b');
fid_out64 = fopen(out_64bit_path, 'w', 'b');

if fid_short < 0, error('短积分文件打开失败。'); end
if fid_long  < 0, error('长积分文件打开失败。'); end
if fid_out16 < 0, error('16-bit 输出文件创建失败。'); end
if fid_out64 < 0, error('64-bit 输出文件创建失败。'); end

cleanup_obj = onCleanup(@() close_all_files(fid_short, fid_long, fid_out16, fid_out64));

%% 4. 实时显示窗口 -------------------------------------------------------
hFig = figure('Name', '多帧高动态融合实时预览 - 稳健修正版', ...
    'NumberTitle', 'off', 'Position', [100, 100, 800, 600]);
hAx = axes('Parent', hFig);
hImg = imshow(zeros(img_h, img_w, 'uint16'), [], 'Parent', hAx);
title(hAx, '准备处理...');
colormap(hAx, 'gray');

%% 5. 流式多帧处理循环 ---------------------------------------------------
processed_frames = 0;

for f = 1:num_frames
    % 5.1 读取第 f 帧
    img_short = read_next_frame(fid_short, raw_w, raw_h, img_w, img_h);
    img_long  = read_next_frame(fid_long,  raw_w, raw_h, img_w, img_h);

    if isempty(img_short) || isempty(img_long)
        fprintf('=> 数据流读尽，在第 %d 帧处提前结束。\n', f-1);
        break;
    end

    % 5.2 NUC + 盲元替换
    img_short_nuc = K2 .* img_short + B2;
    img_long_nuc  = K2 .* img_long  + B2;

    img_short_nuc = max(0, min(max_dn, img_short_nuc));
    img_long_nuc  = max(0, min(max_dn, img_long_nuc));

    img_short_clean = apply_bpc(img_short_nuc, blind_mask);
    img_long_clean  = apply_bpc(img_long_nuc,  blind_mask);

    % 5.3 正确按有效位深归一化
    I_short = img_short_clean / max_dn;
    I_long  = img_long_clean  / max_dn;

    % 5.4 自动估计短积分到长积分的响应比例，并做时间平滑
    if use_auto_exp_ratio
        exp_ratio_now = estimate_exposure_ratio(I_short, I_long, blind_mask, exp_ratio_min, exp_ratio_max);
        if ~isnan(exp_ratio_now)
            if processed_frames == 0
                exp_ratio_state = exp_ratio_now;
            else
                exp_ratio_state = exp_ratio_smooth_alpha * exp_ratio_state + ...
                    (1 - exp_ratio_smooth_alpha) * exp_ratio_now;
            end
        end
    else
        exp_ratio_state = 1.0;
    end

    % 注意：融合域中短积分做曝光响应补偿，但不在这里强行裁剪到 1，避免提前丢 HDR 高亮信息
    I_short_fusion = I_short * exp_ratio_state;
    I_long_fusion  = I_long;

    % 5.5 由长积分饱和程度生成权重
    W_long_base = 0.5 * (1 - tanh((I_long - sat_thresh) / trans_width));
    W_long_base = max(0, min(1, W_long_base));
    W_short_base = 1.0 - W_long_base;

    % 5.6 Guided Filter 平滑权重。用长积分作引导，避免短/长图像亮度域不一致导致权重边界乱跑。
    W_short_gf = imguidedfilter(W_short_base, I_long, ...
        'NeighborhoodSize', [r_gf r_gf], 'DegreeOfSmoothing', eps_gf);
    W_long_gf = imguidedfilter(W_long_base, I_long, ...
        'NeighborhoodSize', [r_gf r_gf], 'DegreeOfSmoothing', eps_gf);

    W_short_gf = max(0, min(1, W_short_gf));
    W_long_gf  = max(0, min(1, W_long_gf));

    W_sum = W_short_gf + W_long_gf + 1e-12;
    W_short = W_short_gf ./ W_sum;
    W_long  = W_long_gf  ./ W_sum;

    % 5.7 金字塔构建与稳健频段融合
    pyr_W_short = gaussian_pyramid(W_short, level);
    pyr_W_long  = gaussian_pyramid(W_long,  level);
    pyr_I_short = laplacian_pyramid(I_short_fusion, level);
    pyr_I_long  = laplacian_pyramid(I_long_fusion,  level);

    pyr_fused = cell(1, level);

    for i = 1:level
        if i == level
            % 低频层：按权重平滑融合，保证整体亮度自然过渡
            pyr_fused{i} = pyr_W_short{i} .* pyr_I_short{i} + ...
                           pyr_W_long{i}  .* pyr_I_long{i};
        else
            L_S = pyr_I_short{i};
            L_L = pyr_I_long{i};

            % 强饱和/强眩光区域才切掉长积分高频
            glare_mask = pyr_W_long{i} < glare_cut;

            % 常规区域：用权重融合高频，避免 winner-take-all 带来的假边和噪声
            L_fused = pyr_W_short{i} .* L_S + pyr_W_long{i} .* L_L;

            % 仅在强饱和区域：短积分高频接管
            L_fused(glare_mask) = L_S(glare_mask);

            % 保守细节增益
            pyr_fused{i} = L_fused * detail_gain(i);
        end
    end

    % 5.8 重构 HDR 融合图。这里只压负值，不提前压到 1。
    I_fused_hdr = reconstruct_laplacian_pyramid(pyr_fused);
    I_fused_hdr = max(0, I_fused_hdr);

    % 5.9 序列稳定 tone mapping，用于 16-bit 显示/保存
    [I_mapped, tone_low_state, tone_high_state] = stable_tone_mapping( ...
        I_fused_hdr, tone_low_state, tone_high_state, tone_low_prc, tone_high_prc, ...
        tone_smooth_alpha, gamma_value, processed_frames == 0);

    img_fused_16bit = uint16(round(I_mapped * 65535));

    % 5.10 流式写入。注意转置，保持与读取 reshape 方向对应。
    fwrite(fid_out16, img_fused_16bit', 'uint16');
    fwrite(fid_out64, I_fused_hdr', 'double');

    processed_frames = processed_frames + 1;

    % 5.11 实时显示
    if isvalid(hImg)
        set(hImg, 'CData', img_fused_16bit);
        title(hAx, sprintf('第 %d / %d 帧 | expRatio=%.3f | sat=%.2f', ...
            f, num_frames, exp_ratio_state, sat_thresh));
        drawnow limitrate;
    end
end

% onCleanup 会自动关闭文件，这里也给出完成信息
disp('==== 图像融合完成 ====');
fprintf('实际处理帧数: %d\n', processed_frames);
fprintf('16-bit 序列文件保存在: %s\n', out_16bit_path);
fprintf('64-bit HDR 浮点序列文件保存在: %s\n', out_64bit_path);


% =========================================================================
% 函数区 1：文件读取
% =========================================================================
function img = read_next_frame(fid, raw_w, raw_h, img_w, img_h)
    rawData = fread(fid, raw_w * raw_h, 'uint16=>uint16');
    if numel(rawData) < raw_w * raw_h
        img = [];
        return;
    end

    img_raw = reshape(rawData, [raw_w, raw_h])';

    if raw_h < img_h || raw_w < img_w
        error('raw_w/raw_h 小于有效图像尺寸 img_w/img_h，请检查尺寸配置。');
    end

    img = double(img_raw(1:img_h, 1:img_w));
end

function img_avg = load_average_frames(filepath, raw_w, raw_h, img_w, img_h, n_frames)
    fid = fopen(filepath, 'r', 'b');
    if fid < 0
        error('标定文件打开失败: %s', filepath);
    end
    c = onCleanup(@() fclose(fid));

    acc = zeros(img_h, img_w);
    count = 0;

    for k = 1:n_frames
        img = read_next_frame(fid, raw_w, raw_h, img_w, img_h);
        if isempty(img)
            break;
        end
        acc = acc + img;
        count = count + 1;
    end

    if count == 0
        error('标定文件没有读到完整帧: %s', filepath);
    end

    img_avg = acc / count;
    fprintf('标定文件 %s 实际平均帧数: %d\n', filepath, count);
end

function close_all_files(varargin)
    for i = 1:nargin
        fid = varargin{i};
        if ~isempty(fid) && fid > 0
            try
                fclose(fid);
            catch
            end
        end
    end
end


% =========================================================================
% 函数区 2：NUC 与 BPC
% =========================================================================
function [mask_dead, mask_hot, blind_mask] = detect_dead_and_overheated_pixels( ...
    low_avg, high_avg, valid_bits, dead_diff_ratio, hot_sat_ratio)

    max_dn = double(2^valid_bits - 1);
    diff_img = max(high_avg - low_avg, 0);

    global_diff_median = median(diff_img(:));
    global_low_median = median(low_avg(:));

    mask_dead = (diff_img < (global_diff_median * dead_diff_ratio)) | ...
                (high_avg < (max_dn * 0.02));

    mask_hot = (low_avg > (max_dn * hot_sat_ratio)) | ...
               (low_avg > (global_low_median + 2000));

    median_low = medfilt2(low_avg, [5 5], 'symmetric');
    mask_hot  = mask_hot  | ((low_avg - median_low) > 300);
    mask_dead = mask_dead | ((low_avg - median_low) < -300);

    blind_mask = mask_dead | mask_hot;
end

function [K, B, bad_mask] = compute_kb_two_point( ...
    low_avg, high_avg, eps_dn, gain_min, gain_max, offset_min, offset_max)

    ref_low = mean(low_avg(:), 'omitnan');
    ref_high = mean(high_avg(:), 'omitnan');

    denom = high_avg - low_avg;
    bad_mask = abs(denom) <= eps_dn;
    denom(bad_mask) = NaN;

    K = (ref_high - ref_low) ./ denom;
    B = ref_low - K .* low_avg;

    bad_mask = bad_mask | isnan(K) | isnan(B) | isinf(K) | isinf(B) | ...
               (K < gain_min) | (K > gain_max) | ...
               (B < offset_min) | (B > offset_max);

    K(bad_mask) = NaN;
    B(bad_mask) = NaN;
end

function [K2, B2] = interpolate_bad_pixels(K, B, bad_mask, passes)
    K2 = K;
    B2 = B;
    bad = bad_mask | isnan(K2) | isnan(B2);

    kernel = [0 1 0; 1 0 1; 0 1 0];

    for p = 1:passes
        valid = double(~bad);

        K_zero = K2;
        B_zero = B2;
        K_zero(bad) = 0;
        B_zero(bad) = 0;

        sumK = imfilter(K_zero, kernel, 'replicate');
        sumB = imfilter(B_zero, kernel, 'replicate');
        cnt  = imfilter(valid,  kernel, 'replicate');

        fillable = bad & (cnt > 0);
        K2(fillable) = sumK(fillable) ./ cnt(fillable);
        B2(fillable) = sumB(fillable) ./ cnt(fillable);

        bad = isnan(K2) | isnan(B2);
        if ~any(bad(:))
            break;
        end
    end

    K_valid = K2(~isnan(K2));
    B_valid = B2(~isnan(B2));

    if isempty(K_valid)
        K2(:) = 1;
    else
        K2(isnan(K2)) = mean(K_valid(:));
    end

    if isempty(B_valid)
        B2(:) = 0;
    else
        B2(isnan(B2)) = mean(B_valid(:));
    end
end

function img_clean = apply_bpc(img, blind_mask)
    img_med = medfilt2(img, [3 3], 'symmetric');
    img_clean = img;
    img_clean(blind_mask) = img_med(blind_mask);
end


% =========================================================================
% 函数区 3：曝光比例估计与 tone mapping
% =========================================================================
function exp_ratio = estimate_exposure_ratio(I_short, I_long, blind_mask, ratio_min, ratio_max)
    % 用非饱和、中等亮度区域估计 I_long / I_short。
    % 这样短积分可以被拉到长积分响应域，但避免亮区/暗区/坏点影响估计。

    mask = ~blind_mask & ...
           isfinite(I_short) & isfinite(I_long) & ...
           (I_long > 0.15) & (I_long < 0.60) & ...
           (I_short > 0.02) & (I_short < 0.70);

    if nnz(mask) < 500
        exp_ratio = NaN;
        return;
    end

    ratios = I_long(mask) ./ max(I_short(mask), 1e-6);
    ratios = ratios(isfinite(ratios));

    if isempty(ratios)
        exp_ratio = NaN;
        return;
    end

    % 去掉极端值，避免局部运动、噪声、非线性区域影响
    lo = prctile(ratios, 10);
    hi = prctile(ratios, 90);
    ratios = ratios(ratios >= lo & ratios <= hi);

    if isempty(ratios)
        exp_ratio = NaN;
    else
        exp_ratio = median(ratios);
        exp_ratio = max(ratio_min, min(ratio_max, exp_ratio));
    end
end

function [I_mapped, low_state, high_state] = stable_tone_mapping( ...
    I_hdr, low_state, high_state, low_prc, high_prc, alpha, gamma_value, is_first_frame)

    vals = I_hdr(:);
    vals = vals(isfinite(vals));

    if isempty(vals)
        I_mapped = zeros(size(I_hdr));
        low_state = 0;
        high_state = 1;
        return;
    end

    p_low = prctile(vals, low_prc);
    p_high = prctile(vals, high_prc);

    if ~isfinite(p_low), p_low = 0; end
    if ~isfinite(p_high), p_high = max(vals); end
    if p_high <= p_low
        p_low = min(vals);
        p_high = max(vals);
    end
    if p_high <= p_low
        p_high = p_low + 1e-6;
    end

    if is_first_frame || isnan(low_state) || isnan(high_state)
        low_state = p_low;
        high_state = p_high;
    else
        low_state = alpha * low_state + (1 - alpha) * p_low;
        high_state = alpha * high_state + (1 - alpha) * p_high;
    end

    den = max(high_state - low_state, 1e-9);
    I_mapped = (I_hdr - low_state) / den;
    I_mapped = max(0, min(1, I_mapped));

    % gamma < 1 会提亮暗部；不要太小，否则亮区更容易变成白块
    I_mapped = I_mapped .^ gamma_value;
    I_mapped = max(0, min(1, I_mapped));
end


% =========================================================================
% 函数区 4：金字塔操作
% =========================================================================
function pyr = gaussian_pyramid(img, level)
    pyr = cell(1, level);
    pyr{1} = img;
    for i = 2:level
        pyr{i} = impyramid(pyr{i-1}, 'reduce');
    end
end

function pyr = laplacian_pyramid(img, level)
    g_pyr = gaussian_pyramid(img, level);
    pyr = cell(1, level);

    for i = 1:level-1
        expanded = impyramid(g_pyr{i+1}, 'expand');
        [h, w] = size(g_pyr{i});
        [eh, ew] = size(expanded);

        if eh < h || ew < w
            expanded = padarray(expanded, [max(0, h-eh), max(0, w-ew)], 'replicate', 'post');
        end

        expanded = expanded(1:h, 1:w);
        pyr{i} = g_pyr{i} - expanded;
    end

    pyr{level} = g_pyr{level};
end

function img = reconstruct_laplacian_pyramid(pyr)
    level = length(pyr);
    img = pyr{level};

    for i = level-1:-1:1
        expanded = impyramid(img, 'expand');
        [h, w] = size(pyr{i});
        [eh, ew] = size(expanded);

        if eh < h || ew < w
            expanded = padarray(expanded, [max(0, h-eh), max(0, w-ew)], 'replicate', 'post');
        end

        expanded = expanded(1:h, 1:w);
        img = pyr{i} + expanded;
    end
end
