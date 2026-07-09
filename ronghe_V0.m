% =========================================================================
% 16-bit 大端多重曝光图像融合 - 【全链路版：自带本底NUC与盲元补偿】
% 包含从 648*513 剥离辅助数据、自动两点法校正、四邻域插值及多尺度金字塔融合
% =========================================================================
clear; clc;

% 【工程配置】定义探测器输出的原始含有辅助数据的尺寸 
raw_w = 640; 
raw_h = 512; 
valid_bits = 14; % 有效位深 (如 14-bit)

%% 1. 选择标定文件与待融合文件 (全裸数据)
disp('=== 第一阶段：读取两点法标定(黑体)数据 ===');
[file_calib_low, path_calib_low] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '1. 请选择【低温/短积分黑体】本底数据');
if isequal(file_calib_low, 0), return; end
[file_calib_high, path_calib_high] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '2. 请选择【高温/长积分黑体】本底数据', path_calib_low);
if isequal(file_calib_high, 0), return; end

disp('=== 第二阶段：读取待融合的高动态场景数据 ===');
[file_short, path_short] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '3. 请选择【短积分场景】裸数据 (保留高温细节)', path_calib_high);
if isequal(file_short, 0), return; end
[file_long, path_long] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '4. 请选择【长积分场景】裸数据 (保留暗部细节)', path_short);
if isequal(file_long, 0), return; end

% 1.1 读取包含辅助数据的原始 648*513 矩阵
img_calib_low_raw  = load_16bit_bin(fullfile(path_calib_low, file_calib_low), raw_w, raw_h);
img_calib_high_raw = load_16bit_bin(fullfile(path_calib_high, file_calib_high), raw_w, raw_h);
img_short_raw      = load_16bit_bin(fullfile(path_short, file_short), raw_w, raw_h);
img_long_raw       = load_16bit_bin(fullfile(path_long, file_long), raw_w, raw_h);

% 1.2 剥离辅助数据，提取 640*512 真实像素区域
img_calib_low  = double(img_calib_low_raw(1:512, 1:640));
img_calib_high = double(img_calib_high_raw(1:512, 1:640));
img_short      = double(img_short_raw(1:512, 1:640));
img_long       = double(img_long_raw(1:512, 1:640));

disp('=> 成功剥离 648*513 外壳，开始进行 NUC 校正与盲元提取...');

%% 2. 核心 NUC 校正与盲元提取 (翻译自 Jupyter Notebook)
% 2.1 提取盲元掩膜 (死像元、过热像元、空间异常元)
[~, ~, blind_mask] = detect_dead_and_overheated_pixels(img_calib_low, img_calib_high, valid_bits, 0.15, 0.90);

% 2.2 两点法计算 K 和 B
[K, B, bad_response] = compute_kb_two_point(img_calib_low, img_calib_high, 0.0, 0.2, 5.0, -20000, 20000);
blind_mask = blind_mask | bad_response; % 将 K/B 计算异常的也归入盲元库

fprintf('=> 共提取出 %d 个盲元，正在进行参数插值...\n', sum(blind_mask(:)));

% 2.3 使用四邻域对 K 和 B 的异常点进行插值填补
[K2, B2] = interpolate_bad_pixels(K, B, blind_mask, 4);

% 2.4 应用 NUC 校正 
img_short_nuc = K2 .* img_short + B2;
img_long_nuc  = K2 .* img_long + B2;

% 限制在 14-bit 范围内 (0~16383)
max_dn = (2^valid_bits) - 1;
img_short_nuc = max(0, min(max_dn, img_short_nuc));
img_long_nuc  = max(0, min(max_dn, img_long_nuc));

% 2.5 【关键】：利用 blind_mask 对图像进行真正的物理盲元替换，彻底消灭“暗斑”
img_short_clean = apply_bpc(img_short_nuc, blind_mask);
img_long_clean  = apply_bpc(img_long_nuc, blind_mask);

disp('=> 盲元补偿 (BPC) 完毕，底层图像已纯净，正在进入 16-bit 深度融合...');

%% 3. HDR 图像融合算法
% 映射到 [0, 1] 用于计算权重 (注意：此处除以的是 65535，因为底层容器是 16-bit)
I_short = img_short_clean / 65535.0;
I_long  = img_long_clean  / 65535.0;

% 3.1 对比度提取前做轻微平滑，防止残余微小噪点干扰权重
h_smooth = fspecial('gaussian', 3, 0.5);
h_lap = [0 1 0; 1 -4 1; 0 1 0];
C_short = abs(imfilter(imfilter(I_short, h_smooth, 'replicate'), h_lap, 'replicate'));
C_long  = abs(imfilter(imfilter(I_long, h_smooth, 'replicate'), h_lap, 'replicate'));

% 3.2 曝光度 
sigma_exp = 0.2;
E_short = exp(-0.5 * (I_short - 0.5).^2 / sigma_exp^2);
E_long  = exp(-0.5 * (I_long - 0.5).^2 / sigma_exp^2);

% 3.3 综合基础权重
W_short_base = C_short .* E_short + 1e-12; 
W_long_base  = C_long .* E_long + 1e-12;

W_short_norm = W_short_base ./ (W_short_base + W_long_base);
W_long_norm  = W_long_base  ./ (W_short_base + W_long_base);

% 3.4 引导滤波平滑
r = 15; eps = 0.01; 
W_short_gf = imguidedfilter(W_short_norm, I_short, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);
W_long_gf  = imguidedfilter(W_long_norm, I_long, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);

W_short = W_short_gf ./ (W_short_gf + W_long_gf);
W_long  = W_long_gf  ./ (W_short_gf + W_long_gf);

% 3.5 多尺度金字塔融合
level = 4;
pyr_W_short = gaussian_pyramid(W_short, level);
pyr_W_long  = gaussian_pyramid(W_long, level);
pyr_I_short = laplacian_pyramid(I_short, level);
pyr_I_long  = laplacian_pyramid(I_long, level);

pyr_fused = cell(1, level);
for i = 1:level
    pyr_fused{i} = pyr_W_short{i} .* pyr_I_short{i} + pyr_W_long{i} .* pyr_I_long{i};
end

%% 4. 重建融合图像并输出大端 BIN
I_fused_double = reconstruct_laplacian_pyramid(pyr_fused);
I_fused_double = max(0, min(1, I_fused_double)); 

img_fused_16bit = uint16(I_fused_double * 65535);
disp('16-bit 融合算法执行完成！');

% 保存结果
[save_name, save_path] = uiputfile({'*.bin', '二进制裸数据文件 (*.bin)'}, '5. 保存融合后的大端 BIN 文件', fullfile(path_long, 'HDR_Fused_640x512.bin'));
if ~isequal(save_name, 0)
    save_16bit_bin(fullfile(save_path, save_name), img_fused_16bit);
    disp(['=> 完美！最终文件已保存至: ', fullfile(save_path, save_name)]);
end

figure('Name', '640x512 NUC+HDR 最终效果', 'NumberTitle', 'off');
imshow(img_fused_16bit, []); 
title('16-bit HDR 融合数据 (自动拉伸显示)');


% =========================================================================
%  函数区 1：文件读写
% =========================================================================
function img = load_16bit_bin(filepath, w, h)
    fid = fopen(filepath, 'r', 'b');
    rawData = fread(fid, w*h, 'uint16');
    fclose(fid);
    img = uint16(reshape(rawData, [w, h])');
end

function save_16bit_bin(filepath, img)
    fid = fopen(filepath, 'w', 'b');
    fwrite(fid, img', 'uint16');
    fclose(fid);
end


% =========================================================================
%  函数区 2：Jupyter Notebook 翻译来的核心 NUC 算法 
% =========================================================================
function [mask_dead, mask_hot, blind_mask] = detect_dead_and_overheated_pixels(low_avg, high_avg, valid_bits, dead_diff_ratio, hot_sat_ratio)
    max_dn = (2^valid_bits) - 1;
    diff_img = max(high_avg - low_avg, 0);
    global_diff_median = median(diff_img(:));
    global_low_median = median(low_avg(:));

    % 1. 提取死像元
    mask_dead_no_resp = diff_img < (global_diff_median * dead_diff_ratio);
    mask_dead_bottom = high_avg < (max_dn * 0.02);
    mask_dead = mask_dead_no_resp | mask_dead_bottom;

    % 2. 提取过热像元
    mask_hot_sat = low_avg > (max_dn * hot_sat_ratio);
    mask_hot_dark_current = low_avg > (global_low_median + 2000);
    mask_hot = mask_hot_sat | mask_hot_dark_current;

    % 3. 空间孤立坏点 (防漏检)
    median_low = medfilt2(low_avg, [5 5], 'symmetric');
    mask_spatial_hot = (low_avg - median_low) > 300;
    mask_spatial_dead = (low_avg - median_low) < -300;

    mask_hot = mask_hot | mask_spatial_hot;
    mask_dead = mask_dead | mask_spatial_dead;
    blind_mask = mask_dead | mask_hot;
end

function [K, B, bad_mask] = compute_kb_two_point(low_avg, high_avg, eps_dn, gain_min, gain_max, offset_min, offset_max)
    ref_low = mean(low_avg(:));
    ref_high = mean(high_avg(:));
    denom = high_avg - low_avg;
    bad_mask = abs(denom) <= eps_dn;
    
    denom(bad_mask) = NaN; % 避免除0
    K = (ref_high - ref_low) ./ denom;
    B = ref_low - K .* low_avg;

    bad_mask = bad_mask | isnan(K) | isnan(B) | isinf(K) | isinf(B);
    bad_mask = bad_mask | (K < gain_min) | (K > gain_max);
    bad_mask = bad_mask | (B < offset_min) | (B > offset_max);

    K(bad_mask) = NaN;
    B(bad_mask) = NaN;
end

function [K2, B2] = interpolate_bad_pixels(K, B, bad_mask, passes)
    K2 = K; B2 = B; bad = bad_mask;
    kernel = [0 1 0; 1 0 1; 0 1 0]; % 上下左右十字邻域
    
    for p = 1:passes
        valid = double(~bad);
        K_zero = K2; K_zero(bad) = 0;
        B_zero = B2; B_zero(bad) = 0;

        sumK = imfilter(K_zero, kernel, 'replicate');
        sumB = imfilter(B_zero, kernel, 'replicate');
        cnt = imfilter(valid, kernel, 'replicate');

        fillable = bad & (cnt > 0);
        K2(fillable) = sumK(fillable) ./ cnt(fillable);
        B2(fillable) = sumB(fillable) ./ cnt(fillable);

        bad = isnan(K2) | isnan(B2);
    end
    
    % 全局均值兜底极少数无法修复的点
    K_valid = K2(~isnan(K2)); K_mean = mean(K_valid(:));
    B_valid = B2(~isnan(B2)); B_mean = mean(B_valid(:));
    K2(isnan(K2)) = K_mean;
    B2(isnan(B2)) = B_mean;
end

function img_clean = apply_bpc(img, blind_mask)
    % 【新增】：真正的盲元像素替换逻辑，使用 3x3 中值滤掉图像中的脏点
    img_med = medfilt2(img, [3 3], 'symmetric');
    img_clean = img;
    img_clean(blind_mask) = img_med(blind_mask);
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