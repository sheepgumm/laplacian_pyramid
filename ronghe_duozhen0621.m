% =========================================================================
% 16-bit 大端多帧序列曝光图像融合 - 【流式处理序列版】
% 融合了 Tanh 饱和度驱动、Guided Filter 保边滤波、以及 Retinex 物理细节强化
% 新增：自定义处理帧数、流式文件读写、64-bit 双精度 .bin 裸数据输出
% =========================================================================
clear; clc; close all;

% 【工程配置】定义探测器输出的原始含有辅助数据的尺寸 
raw_w = 640; 
raw_h = 512; 
valid_bits = 14; % 有效位深 (如 14-bit)

%% 1. 选择标定文件与待融合文件 ------------------------------------
disp('=== 第一阶段：读取两点法标定(黑体)数据 ===');
[file_calib_low, path_calib_low] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '1. 请选择【低温/短积分黑体】本底数据');
if isequal(file_calib_low, 0), return; end
[file_calib_high, path_calib_high] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '2. 请选择【高温/长积分黑体】本底数据', path_calib_low);
if isequal(file_calib_high, 0), return; end

disp('=== 第二阶段：读取待融合的多帧高动态场景数据 ===');
[file_short, path_short] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '3. 请选择【短积分场景序列】裸数据', path_calib_high);
if isequal(file_short, 0), return; end
[file_long, path_long] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '4. 请选择【长积分场景序列】裸数据', path_short);
if isequal(file_long, 0), return; end

% --- 获取用户想要处理的帧数 ---
prompt = {'请输入要处理融合的总帧数 (如 100):'};
dlgtitle = '多帧序列处理设置';
dims = [1 40];
definput = {'10'};
answer = inputdlg(prompt, dlgtitle, dims, definput);
if isempty(answer), return; end
num_frames = str2double(answer{1});

% --- 选择输出路径 ---
[save_name, save_path] = uiputfile({'*.bin', '二进制裸数据文件 (*.bin)'}, '5. 保存最终 16-bit HDR 大端序列', fullfile(path_long, 'HDR_Sequence_16bit.bin'));
if isequal(save_name, 0), return; end
out_16bit_path = fullfile(save_path, save_name);
% 自动生成 64-bit 浮点矩阵的保存路径
out_64bit_path = fullfile(save_path, strrep(save_name, '.bin', '_64bit_Float.bin'));

%% 2. 前端 NUC 校正与物理盲元提取 (基于第一帧) --------------------------------
disp('=> 正在提取黑体帧进行盲元标定与 NUC 参数计算...');
% NUC 只需要算一次，后续帧复用这套参数
img_calib_low  = load_single_frame(fullfile(path_calib_low, file_calib_low), raw_w, raw_h);
img_calib_high = load_single_frame(fullfile(path_calib_high, file_calib_high), raw_w, raw_h);

[~, ~, blind_mask] = detect_dead_and_overheated_pixels(img_calib_low, img_calib_high, valid_bits, 0.15, 0.90);
[K, B, bad_response] = compute_kb_two_point(img_calib_low, img_calib_high, 0.0, 0.2, 5.0, -20000, 20000);
blind_mask = blind_mask | bad_response; 
[K2, B2] = interpolate_bad_pixels(K, B, blind_mask, 4);

disp('=> NUC 参数计算完毕！准备启动流式多帧融合...');

%% 3. 【流式多帧处理循环】打开所有文件指针 -----------------------
fid_short = fopen(fullfile(path_short, file_short), 'r', 'b'); % 'b' = big-endian
fid_long  = fopen(fullfile(path_long, file_long), 'r', 'b');

% 打开写入指针，以大端模式写入序列
fid_out16 = fopen(out_16bit_path, 'w', 'b'); 
fid_out64 = fopen(out_64bit_path, 'w', 'b');

% 创建一个用于实时显示画面的图窗
hFig = figure('Name', '多帧高动态融合实时预览', 'NumberTitle', 'off', 'Position', [100, 100, 800, 600]);
hAx = axes(hFig);
hImg = imshow(zeros(512, 640, 'uint16'), [], 'Parent', hAx);
title(hAx, '准备处理...');
colormap(hAx, 'gray');

for f = 1:num_frames
    % --- 3.1 依次读取第 f 帧 ---
    img_short = read_next_frame(fid_short, raw_w, raw_h);
    img_long  = read_next_frame(fid_long,  raw_w, raw_h);
    
    % 若到达文件末尾（例如请求 100 帧，但文件只有 50 帧）
    if isempty(img_short) || isempty(img_long)
        disp(['=> 数据流读尽！在第 ', num2str(f-1), ' 帧处提前结束。']);
        break;
    end
    
    % --- 3.2 校正与清洗 (每帧独立执行) ---
    img_short_nuc = max(0, min(16383, K2 .* img_short + B2));
    img_long_nuc  = max(0, min(16383, K2 .* img_long + B2));
    img_short_clean = apply_bpc(img_short_nuc, blind_mask);
    img_long_clean  = apply_bpc(img_long_nuc, blind_mask);

    % --- 3.3 归一化与权重生成 ---
    I_short = img_short_clean / 65535.0;
    I_long  = img_long_clean  / 65535.0;

    sat_thresh = 0.75;  % 【修改】从 0.85 降至 0.75，让短积分更早介入（约 75% 满阱时开始交接）
    trans_width = 0.08; % 【修改】从 0.05 放宽至 0.08，扩大过渡幅度，让短积分占比更大且更平滑
    W_long_base = 0.5 * (1 - tanh((I_long - sat_thresh) / trans_width));
    W_short_base = 1.0 - W_long_base;

    W_sum_base = W_short_base + W_long_base + 1e-12;
    W_short_norm = W_short_base ./ W_sum_base;
    W_long_norm  = W_long_base  ./ W_sum_base;

    % 引导滤波平滑
    r = 15;   eps = 0.01; 
    W_short_gf = imguidedfilter(W_short_norm, I_short, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);
    W_long_gf  = imguidedfilter(W_long_norm, I_long, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);

    W_sum_gf = W_short_gf + W_long_gf + 1e-12;
    W_short = W_short_gf ./ W_sum_gf;
    W_long  = W_long_gf  ./ W_sum_gf;

    % --- 3.4 金字塔构建与频段融合 ---
    level = 5; 
    pyr_W_short = gaussian_pyramid(W_short, level);
    pyr_W_long  = gaussian_pyramid(W_long, level);
    pyr_I_short = laplacian_pyramid(I_short, level);
    pyr_I_long  = laplacian_pyramid(I_long, level);

    pyr_fused = cell(1, level);
    
    % 【新增】定义不同空间频率的细节放大倍数，强力拉取短积分的微小纹理
    detail_gain = [1.8, 1.5, 1.2, 1.0, 1.0]; 

    for i = 1:level
        if i == level
            pyr_fused{i} = pyr_W_short{i} .* pyr_I_short{i} + pyr_W_long{i} .* pyr_I_long{i};
        else
            L_S = pyr_I_short{i};  L_L = pyr_I_long{i};
            
            % 【修改】扩大眩光抑制范围：当长积分权重低于 0.4 时（原来是0.1），彻底切断长积分的高频污染
            glare_mask = pyr_W_long{i} < 0.4; 
            L_L(glare_mask) = 0; 
            
            % 【修改】极值提取偏向短积分：给短积分乘上 1.2 倍权重，让其细节在比较时更容易胜出
            use_short_mask = (abs(L_S * 1.2) > abs(L_L)) | glare_mask;
            
            % 融合并【注入高频增益】
            L_fused = L_S .* use_short_mask + L_L .* (~use_short_mask);
            pyr_fused{i} = L_fused * detail_gain(i);
        end
    end

    % --- 3.5 图像重构与 Gamma 色调映射 ---
    I_fused_double = reconstruct_laplacian_pyramid(pyr_fused);
    I_fused_double = max(0, min(1, I_fused_double)); 

    gamma_value = 0.55; 
    I_mapped = I_fused_double .^ gamma_value;
    p_low = prctile(I_mapped(:), 0.05); 
    p_high = prctile(I_mapped(:), 99.95); 
    I_mapped = (I_mapped - p_low) / (p_high - p_low);
    I_mapped = max(0, min(1, I_mapped));

    % === 满血 16-bit 物理拉伸 ===
    img_fused_16bit = uint16(I_mapped * 65535);

    % === 3.6 流式写入文件 (Append) ===
    % 写入 16-bit (uint16)
    fwrite(fid_out16, img_fused_16bit', 'uint16');
    % 写入 64-bit (double)。这一步最关键：以底层二进制流写入双精度浮点！
    fwrite(fid_out64, I_fused_double', 'double');

    % --- 3.7 实时更新图窗显示 ---
    set(hImg, 'CData', img_fused_16bit);
    title(hAx, sprintf('正在融合第 %d / %d 帧... (满血 16-bit)', f, num_frames));
    drawnow; % 强制刷新窗口
end

% 循环结束，关闭所有文件流指针
fclose(fid_short);
fclose(fid_long);
fclose(fid_out16);
fclose(fid_out64);

disp(['==== 所有图像融合完成 ====']);
disp(['16-bit 序列文件保存在: ', out_16bit_path]);
disp(['64-bit 浮点序列文件保存在: ', out_64bit_path]);


% =========================================================================
%  函数区 1：流式序列文件读取 (不再一次性吃爆内存)
% =========================================================================
function img = read_next_frame(fid, w, h)
    % 每次只读取 w*h 个 16-bit 数据
    rawData = fread(fid, w*h, 'uint16');
    % 检查是否读尽
    if length(rawData) < w*h
        img = [];
        return;
    end
    % 转置为 MATLAB [行, 列]
    img_raw = uint16(reshape(rawData, [w, h])');
    % 固定提取左上角 512x640 的有效区域
    img = double(img_raw(1:512, 1:640));
end

function img = load_single_frame(filepath, w, h)
    % 专门为 NUC 本底标定图使用的快捷读取法
    fid = fopen(filepath, 'r', 'b');
    img = read_next_frame(fid, w, h);
    fclose(fid);
end

% =========================================================================
%  函数区 2：NUC 与 BPC
% =========================================================================
function [mask_dead, mask_hot, blind_mask] = detect_dead_and_overheated_pixels(low_avg, high_avg, valid_bits, dead_diff_ratio, hot_sat_ratio)
    max_dn = (2^valid_bits) - 1;
    diff_img = max(high_avg - low_avg, 0);
    global_diff_median = median(diff_img(:));
    global_low_median = median(low_avg(:));
    mask_dead = (diff_img < (global_diff_median * dead_diff_ratio)) | (high_avg < (max_dn * 0.02));
    mask_hot = (low_avg > (max_dn * hot_sat_ratio)) | (low_avg > (global_low_median + 2000));
    median_low = medfilt2(low_avg, [5 5], 'symmetric');
    mask_hot = mask_hot | ((low_avg - median_low) > 300);
    mask_dead = mask_dead | ((low_avg - median_low) < -300);
    blind_mask = mask_dead | mask_hot;
end

function [K, B, bad_mask] = compute_kb_two_point(low_avg, high_avg, eps_dn, gain_min, gain_max, offset_min, offset_max)
    ref_low = mean(low_avg(:)); ref_high = mean(high_avg(:));
    denom = high_avg - low_avg; bad_mask = abs(denom) <= eps_dn;
    denom(bad_mask) = NaN; 
    K = (ref_high - ref_low) ./ denom; B = ref_low - K .* low_avg;
    bad_mask = bad_mask | isnan(K) | isnan(B) | isinf(K) | isinf(B) | (K < gain_min) | (K > gain_max) | (B < offset_min) | (B > offset_max);
    K(bad_mask) = NaN; B(bad_mask) = NaN;
end

function [K2, B2] = interpolate_bad_pixels(K, B, bad_mask, passes)
    K2 = K; B2 = B; bad = bad_mask;
    kernel = [0 1 0; 1 0 1; 0 1 0]; 
    for p = 1:passes
        valid = double(~bad);
        K_zero = K2; K_zero(bad) = 0; B_zero = B2; B_zero(bad) = 0;
        sumK = imfilter(K_zero, kernel, 'replicate'); sumB = imfilter(B_zero, kernel, 'replicate');
        cnt = imfilter(valid, kernel, 'replicate');
        fillable = bad & (cnt > 0);
        K2(fillable) = sumK(fillable) ./ cnt(fillable); B2(fillable) = sumB(fillable) ./ cnt(fillable);
        bad = isnan(K2) | isnan(B2);
    end
    K_valid = K2(~isnan(K2)); K2(isnan(K2)) = mean(K_valid(:));
    B_valid = B2(~isnan(B2)); B2(isnan(B2)) = mean(B_valid(:));
end

function img_clean = apply_bpc(img, blind_mask)
    img_med = medfilt2(img, [3 3], 'symmetric');
    img_clean = img; img_clean(blind_mask) = img_med(blind_mask);
end

% =========================================================================
%  函数区 3：金字塔操作
% =========================================================================
function pyr = gaussian_pyramid(img, level)
    pyr = cell(1, level); pyr{1} = img;
    for i = 2:level
        pyr{i} = impyramid(pyr{i-1}, 'reduce');
    end
end

function pyr = laplacian_pyramid(img, level)
    g_pyr = gaussian_pyramid(img, level);
    pyr = cell(1, level);
    for i = 1:level-1
        expanded = impyramid(g_pyr{i+1}, 'expand');
        [h, w] = size(g_pyr{i}); [eh, ew] = size(expanded);
        if eh < h || ew < w
            expanded = padarray(expanded, [max(0, h-eh), max(0, w-ew)], 'replicate', 'post');
        end
        expanded = expanded(1:h, 1:w); 
        pyr{i} = g_pyr{i} - expanded;
    end
    pyr{level} = g_pyr{level}; 
end

function img = reconstruct_laplacian_pyramid(pyr)
    level = length(pyr); img = pyr{level};
    for i = level-1:-1:1
        expanded = impyramid(img, 'expand');
        [h, w] = size(pyr{i}); [eh, ew] = size(expanded);
        if eh < h || ew < w
            expanded = padarray(expanded, [max(0, h-eh), max(0, w-ew)], 'replicate', 'post');
        end
        expanded = expanded(1:h, 1:w);
        img = pyr{i} + expanded;
    end
end