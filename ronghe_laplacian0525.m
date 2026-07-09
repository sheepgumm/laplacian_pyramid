% =========================================================================
% 16-bit 大端多重曝光图像融合 - 【MDC-MEF 论文算法严格复现版】
% 包含从 648*513 剥离、NUC、BPC，以及论文的细节金字塔补偿 (Detail Compensate)
% =========================================================================
clear; clc;

% 【工程配置】定义探测器输出的原始含有辅助数据的尺寸 
raw_w = 640; 
raw_h = 512; 
valid_bits = 14; % 有效位深 (如 14-bit)

%% 1. 选择标定文件与待融合文件 (全裸数据) ------------------------------------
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
%img_calib_low  = double(img_calib_low_raw(2:513, 8:647));
%img_calib_high = double(img_calib_high_raw(2:513, 8:647));
%img_short      = double(img_short_raw(2:513, 8:647));
%img_long       = double(img_long_raw(2:513, 8:647));

img_calib_low  = double(img_calib_low_raw(1:512, 1:640));
img_calib_high = double(img_calib_high_raw(1:512, 1:640));
img_short      = double(img_short_raw(1:512, 1:640));
img_long       = double(img_long_raw(1:512, 1:640));

disp('=> 成功剥离 648*513 外壳，开始进行 NUC 校正与盲元提取...');

%% 2. 核心 NUC 校正与盲元提取 ---------------------------------------------
% 2.1 提取盲元掩膜 (死像元、过热像元、空间异常元)
[~, ~, blind_mask] = detect_dead_and_overheated_pixels(img_calib_low, img_calib_high, valid_bits, 0.15, 0.90);

% 2.2 两点法计算 K 和 B
[K, B, bad_response] = compute_kb_two_point(img_calib_low, img_calib_high, 0.0, 0.2, 5.0, -20000, 20000);
blind_mask = blind_mask | bad_response; 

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

% 2.5 【物理盲元替换 (BPC)】：这一步极其关键，防止论文的梯度算子放大点噪声
img_short_clean = apply_bpc(img_short_nuc, blind_mask);
img_long_clean  = apply_bpc(img_long_nuc, blind_mask);

disp('=> 盲元补偿 (BPC) 完毕，底层图像已纯净，进入 MDC-MEF 论文融合算法...');

%% 3. 【严格复现论文】MDC-MEF 细节补偿多曝光融合算法 -----------------------
% 映射到 [0, 1] 用于计算
I_short = img_short_clean / 65535.0;
I_long  = img_long_clean  / 65535.0;

% 论文中指定的 5x5 高斯核 (Eq. 2)
h_gauss = [1 4 6 4 1; 4 16 24 16 4; 6 24 36 24 6; 4 16 24 16 4; 1 4 6 4 1] / 256;

% 提取 0 层高斯分量与细节分量
Gauss_short = imfilter(I_short, h_gauss, 'replicate');
Gauss_long  = imfilter(I_long, h_gauss, 'replicate');
D0_short = I_short - Gauss_short;
D0_long  = I_long - Gauss_long;

% --- 3.1 权重图估计 (Weight map estimation) ---
% 对比度因子 C (Eq. 4)
C_short = abs(D0_short ./ (Gauss_short + 1e-6));
C_long  = abs(D0_long ./ (Gauss_long + 1e-6));

% 曝光度因子 E (Eq. 5, 论文设定 sigma_g = 0.5, sigma_l = 0.2)
mu_short = mean(I_short(:));
mu_long  = mean(I_long(:));
sig_g = 0.5; sig_l = 0.2;
E_short = exp(-((mu_short - 0.5)^2)/(2*sig_g^2) - ((I_short - 0.5).^2)/(2*sig_l^2));
E_long  = exp(-((mu_long - 0.5)^2)/(2*sig_g^2) - ((I_long - 0.5).^2)/(2*sig_l^2));

% 平均亮度因子 B (Eq. 6)
B_short = mu_short^2;
B_long  = mu_long^2;

% 综合权重 W (Eq. 3)
W_short_base = C_short .* E_short .* B_short + 1e-12;
W_long_base  = C_long .* E_long .* B_long + 1e-12;

% 权重归一化 (Eq. 7)
W_sum = W_short_base + W_long_base;
W_short_norm = W_short_base ./ W_sum;
W_long_norm  = W_long_base ./ W_sum;

% --- 3.2 建立多尺度金字塔 ---
level = 5; % 金字塔层数 N
pyr_G_short = gaussian_pyramid(I_short, level);
pyr_G_long  = gaussian_pyramid(I_long, level);
pyr_L_short = laplacian_pyramid(I_short, level);
pyr_L_long  = laplacian_pyramid(I_long, level);

% 细节金字塔 Detail Pyramid (Eq. 1)
pyr_D_short = cell(1, level);
pyr_D_long  = cell(1, level);
for i = 1:level
    pyr_D_short{i} = pyr_G_short{i} - imfilter(pyr_G_short{i}, h_gauss, 'replicate');
    pyr_D_long{i}  = pyr_G_long{i}  - imfilter(pyr_G_long{i},  h_gauss, 'replicate');
end

% 权重高斯金字塔
pyr_W_short = gaussian_pyramid(W_short_norm, level);
pyr_W_long  = gaussian_pyramid(W_long_norm, level);

% --- 3.3 多尺度融合与细节补偿 (Multi-scale fusion) ---
alpha = 0.2; % 权重更新参数 (论文默认 0.2)
beta = 0.5;  % 细节补偿参数 (Eq. 10，可微调：越大边缘细节越锐利)

pyr_L_fused = cell(1, level);

for i = 1:level
    W_S = pyr_W_short{i};
    W_L = pyr_W_long{i};

    % 权重更新 (Eq. 8): 当 l >= N-3 时，用图像拉普拉斯金字塔绝对值补偿权重
    % MATLAB索引从1开始，所以 N-3 对应的起始层是 level - 3 + 1
    if i >= (level - 2) 
        W_S = W_S + alpha * abs(pyr_L_short{i});
        W_L = W_L + alpha * abs(pyr_L_long{i});
    end

    % 逐层重新归一化权重 (Eq. 9 分母)
    W_sum = W_S + W_L + 1e-12;
    W_S = W_S ./ W_sum;
    W_L = W_L ./ W_sum;

    % 融合 Laplacian 和 Detail (Eq. 9)
    L_fused = W_S .* pyr_L_short{i} + W_L .* pyr_L_long{i};
    D_fused = W_S .* pyr_D_short{i} + W_L .* pyr_D_long{i};

    % 细节补偿 (Eq. 10)
    pyr_L_fused{i} = L_fused + beta * D_fused;
end

%% 4. 重建融合图像并输出 (Eq. 11, 12) ---------------------------------------
I_fused_double = reconstruct_laplacian_pyramid(pyr_L_fused);
I_fused_double = max(0, min(1, I_fused_double)); 

% 映射回 16-bit 物理数据空间
img_fused_16bit = uint16(I_fused_double * 65535);
disp('16-bit 论文 MDC-MEF 算法执行完成！');

% 保存结果
[save_name, save_path] = uiputfile({'*.bin', '二进制裸数据文件 (*.bin)'}, '5. 保存融合后的大端 BIN 文件', fullfile(path_long, 'HDR_MDC_MEF_640x512.bin'));
if ~isequal(save_name, 0)
    save_16bit_bin(fullfile(save_path, save_name), img_fused_16bit);
    disp(['=> 完美！最终文件已保存至: ', fullfile(save_path, save_name)]);
end

figure('Name', '640x512 MDC-MEF 最终效果', 'NumberTitle', 'off');
imshow(img_fused_16bit, []); 
title('16-bit HDR 融合数据 (MDC-MEF, 自动拉伸)');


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

    mask_dead_no_resp = diff_img < (global_diff_median * dead_diff_ratio);
    mask_dead_bottom = high_avg < (max_dn * 0.02);
    mask_dead = mask_dead_no_resp | mask_dead_bottom;

    mask_hot_sat = low_avg > (max_dn * hot_sat_ratio);
    mask_hot_dark_current = low_avg > (global_low_median + 2000);
    mask_hot = mask_hot_sat | mask_hot_dark_current;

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
    
    denom(bad_mask) = NaN; 
    K = (ref_high - ref_low) ./ denom;
    B = ref_low - K .* low_avg;

    bad_mask = bad_mask | isnan(K) | isnan(B) | isinf(K) | isinf(B);
    bad_mask = bad_mask | (K < gain_min) | (K > gain_max);
    bad_mask = bad_mask | (B < offset_min) | (B > offset_max);

    K(bad_mask) = NaN; B(bad_mask) = NaN;
end

function [K2, B2] = interpolate_bad_pixels(K, B, bad_mask, passes)
    K2 = K; B2 = B; bad = bad_mask;
    kernel = [0 1 0; 1 0 1; 0 1 0]; 
    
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
    
    K_valid = K2(~isnan(K2)); K_mean = mean(K_valid(:));
    B_valid = B2(~isnan(B2)); B_mean = mean(B_valid(:));
    K2(isnan(K2)) = K_mean; B2(isnan(B2)) = B_mean;
end

function img_clean = apply_bpc(img, blind_mask)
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