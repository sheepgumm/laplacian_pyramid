% =========================================================================
% 16-bit 大端多重曝光图像融合 - 【纯软件画质极限版】
% 融合了 Tanh 饱和度驱动、Guided Filter 保边滤波、以及 Retinex 物理细节强化
% =========================================================================
clear; clc;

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

disp('=== 第二阶段：读取待融合的高动态场景数据 ===');
[file_short, path_short] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '3. 请选择【短积分场景】裸数据 (保留高温细节)', path_calib_high);
if isequal(file_short, 0), return; end
[file_long, path_long] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据'}, '4. 请选择【长积分场景】裸数据 (保留暗部细节)', path_short);
if isequal(file_long, 0), return; end

% 1.1 读取原始矩阵并剥离 648*513 外壳
img_calib_low  = double(load_16bit_bin_slice(fullfile(path_calib_low, file_calib_low), raw_w, raw_h));
img_calib_high = double(load_16bit_bin_slice(fullfile(path_calib_high, file_calib_high), raw_w, raw_h));
img_short      = double(load_16bit_bin_slice(fullfile(path_short, file_short), raw_w, raw_h));
img_long       = double(load_16bit_bin_slice(fullfile(path_long, file_long), raw_w, raw_h));

disp('=> 成功提取 640*512 纯净数据，开始 NUC 与 盲元提取...');

%% 2. NUC 校正与物理盲元提取 (BPC) ---------------------------------------------
[~, ~, blind_mask] = detect_dead_and_overheated_pixels(img_calib_low, img_calib_high, valid_bits, 0.15, 0.90);
[K, B, bad_response] = compute_kb_two_point(img_calib_low, img_calib_high, 0.0, 0.2, 5.0, -20000, 20000);
blind_mask = blind_mask | bad_response; 

[K2, B2] = interpolate_bad_pixels(K, B, blind_mask, 4);

img_short_nuc = max(0, min(16383, K2 .* img_short + B2));
img_long_nuc  = max(0, min(16383, K2 .* img_long + B2));

% 盲元补偿：用中值滤波彻底抹除物理暗斑的根源
img_short_clean = apply_bpc(img_short_nuc, blind_mask);
img_long_clean  = apply_bpc(img_long_nuc, blind_mask);
disp('=> 底层图像已洗净，进入画质极限融合流水线...');

%% 3. 【画质极限锐化版】HDR 图像融合算法 -----------------------
I_short = img_short_clean / 65535.0;
I_long  = img_long_clean  / 65535.0;

% --- 3.1 【论文 4.2.1 版】初始权重图联合计算 ---
% 包含自适应曝光、对比度、局部方差三个权重因子

% (1) 曝光权重因子 (Exposure) - 引入自适应期望均值
sigma_E = 0.2; % 高斯函数标准差
mu_short = mean(I_short(:));
mu_long  = mean(I_long(:));

% 计算自适应期望均值 (对应论文 公式 4-5)
if mu_short <= 0.3 || mu_short >= 0.7
    hat_mu_short = 1 - mu_short;
else
    hat_mu_short = mu_short;
end

if mu_long <= 0.3 || mu_long >= 0.7
    hat_mu_long = 1 - mu_long;
else
    hat_mu_long = mu_long;
end

% 计算曝光权重 (对应论文 公式 4-4)
E_short = exp(-((I_short - hat_mu_short).^2) / (2 * sigma_E^2));
E_long  = exp(-((I_long - hat_mu_long).^2)  / (2 * sigma_E^2));

% (2) 对比度权重因子 (Contrast) (对应论文 公式 4-8, 4-9)
% 采用 3x3 拉普拉斯算子提取
h_lap = [0 -1 0; -1 4 -1; 0 -1 0];
C_short = abs(imfilter(I_short, h_lap, 'replicate'));
C_long  = abs(imfilter(I_long, h_lap, 'replicate'));

% (3) 局部方差权重因子 (Local Variance) (对应论文 公式 4-10)
% 使用 5x5 窗口快速计算局部像素方差: Var(X) = E(X^2) - [E(X)]^2
h_var = fspecial('average', [5 5]);
mean_short = imfilter(I_short, h_var, 'replicate');
V_short = imfilter(I_short.^2, h_var, 'replicate') - mean_short.^2;
V_short = max(0, V_short); % 防止浮点误差出现极小负数

mean_long = imfilter(I_long, h_var, 'replicate');
V_long = imfilter(I_long.^2, h_var, 'replicate') - mean_long.^2;
V_long = max(0, V_long);

% (4) 初始权重联合计算与归一化 (对应论文 公式 4-11, 4-12)
% 论文中提到的指数 omega_E, omega_C, omega_V 默认均取 1
W_short_base = E_short .* C_short .* V_short + 1e-12;
W_long_base  = E_long  .* C_long  .* V_long  + 1e-12;

W_sum_base = W_short_base + W_long_base;
W_short_norm = W_short_base ./ W_sum_base;
W_long_norm  = W_long_base  ./ W_sum_base;

% --- 3.2 引导滤波参数微调 (稍微放松一点点，防止微观锯齿) ---
r = 7;        
eps = 1e-3;   % 【微调】从 1e-4 放宽到 1e-3，让边缘咬合得稍微柔和一丝，防振铃
W_short_gf = imguidedfilter(W_short_norm, I_short, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);
W_long_gf  = imguidedfilter(W_long_norm, I_long, 'NeighborhoodSize', [r r], 'DegreeOfSmoothing', eps);

W_sum_gf = W_short_gf + W_long_gf + 1e-12;
W_short = W_short_gf ./ W_sum_gf;
W_long  = W_long_gf  ./ W_sum_gf;

% --- 3.3 构建金字塔 ---
level = 5; 
pyr_W_short = gaussian_pyramid(W_short, level);
pyr_W_long  = gaussian_pyramid(W_long, level);
pyr_I_short = laplacian_pyramid(I_short, level);
pyr_I_long  = laplacian_pyramid(I_long, level);

pyr_fused = cell(1, level);

% --- 3.4 融合与【频段自适应细节注入】 ---
% 【核心修复】：为金字塔的每一层单独设置增益！
% 第1层(最细微纹理)：强增益 1.6
% 第2层(中等纹理)：中等增益 1.3
% 第3、4层(宏观大边缘)：不增益 1.0 (这是防止烙铁头周围出现黑圈的根本)
detail_boost_array = [1.6, 1.3, 1.0, 1.0, 1.0]; 

for i = 1:level
    if i == level
        % 顶层低频 (光照L)
        pyr_fused{i} = pyr_W_short{i} .* pyr_I_short{i} + pyr_W_long{i} .* pyr_I_long{i};
    else
        % 底层高频 (反射率R)
        L_S = pyr_I_short{i};
        L_L = pyr_I_long{i};
        
        glare_mask = pyr_W_long{i} < 0.1; 
        L_L(glare_mask) = 0; 
        
        % 极值提取法：选出最强梯度的物理边缘
        use_short_mask = abs(L_S) > abs(L_L);
        L_fused = L_S .* use_short_mask + L_L .* (~use_short_mask);
        
        % 【精准打击】：根据当前所在的频段层级，给予不同的锐化增益
        pyr_fused{i} = L_fused * detail_boost_array(i);
    end
end

%% 4. 重建与全局平滑色调映射 (彻底消灭网格与条纹)
I_fused_double = reconstruct_laplacian_pyramid(pyr_fused);
I_fused_double = max(0, min(1, I_fused_double)); 

% =========================================================
% 全局 Gamma 色调映射 (无网格，绝不产生块状斑与割裂)
% =========================================================
% 原理：通过全局指数运算，把挤压在底部的暗区(背景)提亮，
% 同时完美保持亮区(烙铁头)的柔和渐变，不引入任何空间上的局部断层。

gamma_value = 0.55; % 核心参数：数值越小 (<1)，常温背景被提亮得越多，细节越清晰
I_mapped = I_fused_double .^ gamma_value;

% 全局极值拉伸 (掐头去尾，让对比度铺满，但保持绝对平滑)
p_low = prctile(I_mapped(:), 0.05); % 截断最暗的 0.05%
p_high = prctile(I_mapped(:), 99.95); % 截断最亮的 0.05%
I_mapped = (I_mapped - p_low) / (p_high - p_low);

% 严格限制在 [0, 1] 范围
I_mapped = max(0, min(1, I_mapped));

% =========================================================
% 【核心修改】：映射回 14-bit 物理数据空间
% 最大值为 2^14 - 1 = 16383。MATLAB 依然使用 uint16 作为存储容器。
% =========================================================
img_fused_14bit = uint16(I_mapped * 16383);
disp('14-bit 极限画质融合与全局色调映射执行完成！');

% 保存结果
[save_name, save_path] = uiputfile({'*.bin', '二进制裸数据文件 (*.bin)'}, '5. 保存最终 14-bit HDR 大端 BIN 文件', fullfile(path_long, 'HDR_Ultimate_Smooth_14bit.bin'));
if ~isequal(save_name, 0)
    % 写入文件时依然调用底层的 uint16 大端写入函数，高两位天然为 0
    save_16bit_bin(fullfile(save_path, save_name), img_fused_14bit);
    disp(['=> 完美！14-bit 最终文件已保存至: ', fullfile(save_path, save_name)]);
end

figure('Name', '640x512 画质极限版最终效果 (14-bit)', 'NumberTitle', 'off', 'Position', [100, 100, 800, 600]);
% MATLAB 的 imshow 加了 [] 会自动寻找最大值(16383)和最小值(0)进行视觉拉伸，所以看起来一样通透
imshow(img_fused_14bit, []); 
title('14-bit 极限画质 (无条纹、无块状斑、全局平滑)');

% =========================================================================
%  函数区 1：底层文件读写与切片 (合二为一)
% =========================================================================
function img_slice = load_16bit_bin_slice(filepath, w, h)
    fid = fopen(filepath, 'r', 'b');
    rawData = fread(fid, w*h, 'uint16');
    fclose(fid);
    img_raw = uint16(reshape(rawData, [w, h])');
    % 直接在这里完成切片 648*513 -> 640*512
    img_slice = img_raw(1:512, 1:640);
end

function save_16bit_bin(filepath, img)
    fid = fopen(filepath, 'w', 'b');
    fwrite(fid, img', 'uint16');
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