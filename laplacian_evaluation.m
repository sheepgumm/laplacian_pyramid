% =========================================================================
% 探测器动态范围 (DR) 与均方根时间噪声 (Temporal Noise) 自动分析计算器
% 新增：智能文件格式自动识别 (支持 16-bit uint16 与 64-bit double 浮点裸数据)
% =========================================================================
clear; clc; close all;

% 1. 物理参数配置 (依据 640 * 512 面阵探测器设定)
img_w = 640; 
img_h = 512;
num_pixels = img_w * img_h;

disp('==================================================================');
disp('   高灵敏度长波红外焦平面探测器 动态范围 (DR) 与时间噪声分析系统   ');
disp('==================================================================');

%% 2. 交互式选择多帧大端裸数据文件 --------------------------------------
disp('等待用户选择待分析的多帧大端裸数据序列...');
[fileName, pathName] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据文件 (*.bin, *.dat, *.raw)'}, ...
                                  '请选择大端多帧红外场景序列');

if isequal(fileName, 0)
    disp('用户取消了操作。');
    return;
end
fullFilePath = fullfile(pathName, fileName);

% --- 自动检测文件数据类型：通过文件大小和文件名进行智能研判 ---
fileInfo = dir(fullFilePath);
fileSize = fileInfo.bytes;
bytesPerFrame16 = num_pixels * 2; % 16-bit (uint16) 占 2 字节
bytesPerFrame64 = num_pixels * 8; % 64-bit (double) 占 8 字节

isFloat64 = false;
% 如果文件大小能被双精度单帧整除，且包含 Float 字样，或者不能被 16-bit 整除，判定为双精度
if mod(fileSize, bytesPerFrame64) == 0 && (contains(fileName, 'Float') || mod(fileSize, bytesPerFrame16) ~= 0)
    isFloat64 = true;
    dataType = 'double';
    bytesPerPixel = 8;
    total_file_frames = fileSize / bytesPerFrame64;
    disp('==================================================================');
    disp('=> [智能识别]：成功检测到 64-bit 双精度浮点线性裸数据 (Double Float)!');
    disp('==================================================================');
else
    dataType = 'uint16';
    bytesPerPixel = 2;
    total_file_frames = fileSize / bytesPerFrame16;
    disp('==================================================================');
    disp('=> [智能识别]：成功检测到 16-bit 无符号整数色调映射数据 (uint16)。');
    disp('==================================================================');
end

% 根据识别到的数据类型，自适应给出默认参数弹窗
if isFloat64
    default_frames = num2str(min(50, total_file_frames));
    def_dn_max = '1.0';  % 归一化线性域最大值为 1.0
    def_dn_ped = '0.0';  % 归一化线性域本底为 0.0
else
    default_frames = num2str(min(50, total_file_frames));
    def_dn_max = '65535'; % 16-bit 满量程
    def_dn_ped = '0';
end

prompt = {
    '1. 请输入需要读取并参与噪声统计的帧数 (建议 30 帧以上):', ...
    '2. 探测器物理饱和天花板 DNmax (双精度线性域设为 1.0, 16-bit设为 65535):', ...
    '3. 系统本底偏置 DNpedestal (默认估算请填 0, 若有标定本底请输入对应DN):'
};
dlgtitle = '探测器动态范围测试参数配置';
dims = [1 60];
definput = {default_frames, def_dn_max, def_dn_ped};
answer = inputdlg(prompt, dlgtitle, dims, definput);

if isempty(answer)
    disp('已取消参数设置。');
    return;
end

num_frames = round(str2double(answer{1}));
user_dn_max = str2double(answer{2});
user_dn_pedestal = str2double(answer{3});

%% 3. 流式读取多帧裸数据 -----------------------------------------------
disp('正在以大端字节序 (Big-Endian) 读入数据帧并进行时间轴重组...');

fid = fopen(fullFilePath, 'r', 'b'); % 'b' 代表 ieee-be 大端模式
if fid == -1
    error('无法打开文件，请检查文件是否被占用。');
end

% 动态申请内存 [高度 x 宽度 x 帧数]
all_frames = zeros(img_h, img_w, num_frames);

actual_frames_read = 0;
for f = 1:num_frames
    % 根据检测的数据类型使用不同精度读取
    rawData = fread(fid, num_pixels, dataType);
    if length(rawData) < num_pixels
        disp(['[提示] 文件中有效帧不足，已为您提前截断读取。实际读取帧数: ', num2str(f-1)]);
        break;
    end
    
    % 转置为标准的 512x640 图像矩阵
    frame_matrix = reshape(rawData, [img_w, img_h])';
    all_frames(:, :, f) = double(frame_matrix);
    actual_frames_read = f;
end
fclose(fid);

if actual_frames_read < 10
    error('实际读取的帧数过少 (小于 10 帧)，时间噪声统计不具备置信度，请重新选择文件。');
end

% 截取实际读取的有效帧数
all_frames = all_frames(:, :, 1:actual_frames_read);

%% 4. 执行时间统计与噪声解耦计算 ----------------------------------------
disp('正在进行全像素时间轴均值与标准差投影运算...');

% 计算每个像素在时间轴上的平均值
mean_map = mean(all_frames, 3);

% 计算每个像素在时间轴上的标准差 (代表该像元的时间均方根噪声)
std_map = std(all_frames, 0, 3);

% 4.1 提取噪底 (使用空间中位数剔除盲元，获取纯净系统时间噪底)
noise_sigma = median(std_map(:));

% 4.2 确定系统有效摆幅上下限
if user_dn_pedestal == 0
    if isFloat64
        % 双精度浮点由于未拉伸，直接采用全图的 0.1% 百分位数作为估算暗本底偏置
        dn_pedestal = prctile(mean_map(:), 0.1);
    else
        dn_pedestal = prctile(mean_map(:), 0.1);
    end
else
    dn_pedestal = user_dn_pedestal;
end

dn_max = user_dn_max;

% 4.3 物理动态范围 DR 计算
dr_signal_swing = dn_max - dn_pedestal;
system_dr = 20 * log10(dr_signal_swing / noise_sigma);

%% 5. 渲染 3D 视觉指标面板 ---------------------------------------------
disp('数据统计计算完毕，正在渲染 3D 物理指标面板...');

% 创建可视窗口
h_fig = figure('Color', 'w', 'Position', [100, 100, 1100, 750], 'Name', '红外成像机芯物理动态范围分析');

% 5.1 绘制 3D 时间均方根噪声图 (展示底噪起伏)
subplot(2, 2, 1);
step = 4; % 自适应降采样网格
[X, Y] = meshgrid(1:step:img_w, 1:step:img_h);
Z_noise = std_map(1:step:end, 1:step:end);
surf(X, Y, Z_noise);
shading faceted; colormap(jet);
xlabel('Spatial X'); ylabel('Spatial Y'); 
if isFloat64
    zlabel('Noise \sigma (Linear Float)');
    title('2D Temporal Noise Distribution Map (Linear Domain)');
else
    zlabel('Noise \sigma (DN)');
    title('2D Temporal Noise Distribution Map (Tone-Mapped Domain)');
end
view(-35, 45);
grid on;

% 5.2 绘制噪声分布直方图
subplot(2, 2, 2);
histogram(std_map(:), 'FaceColor', [0.2 0.6 0.8], 'EdgeColor', 'none');
xlim([0, prctile(std_map(:), 99)]); % 截断 99% 的异常噪点便于显示
if isFloat64
    xlabel('Temporal Noise \sigma_{noise} (Linear Float)');
else
    xlabel('Temporal Noise \sigma_{noise} (DN)');
end
ylabel('Pixel Counts');
title('System Noise Distribution Histogram');
grid on;

% 5.3 绘制时间平均灰度图像
subplot(2, 2, 3);
if isFloat64
    imshow(mean_map, []);
else
    imshow(uint16(mean_map), []);
end
title('Temporal Mean Image Map (Average Intensity)');
colorbar;

% 5.4 绘制核心物理性能指标综合看板
subplot(2, 2, 4);
axis off;
text(0.1, 0.9, '长波红外成像系统物理性能指标', 'FontSize', 14, 'FontWeight', 'bold');
text(0.1, 0.7, sprintf('■ 数据域类型 (Data Domain): %s', dataType), 'FontSize', 11, 'FontWeight', 'bold');
text(0.1, 0.58, sprintf('■ 分析场景帧数 (Frames Analyzed): %d', actual_frames_read), 'FontSize', 11);
text(0.1, 0.46, sprintf('■ 最大有效电幅 (DN_{max}): %.6f', dn_max), 'FontSize', 11);
text(0.1, 0.34, sprintf('■ 物理偏置底 (DN_{pedestal}): %.6f', dn_pedestal), 'FontSize', 11);
text(0.1, 0.22, sprintf('■ 时间均方根噪声 (\\sigma_{noise}): %.6f', noise_sigma), 'FontSize', 11);

% 突出显示动态范围计算结果
text(0.1, 0.02, sprintf('★ 系统动态范围 (Dynamic Range): %.2f dB', system_dr), ...
     'FontSize', 13, 'FontWeight', 'bold', 'Color', 'r');

disp('==================================================================');
fprintf('分析完成！当前分析的是 【%s】 线性物理数据。\n', dataType);
fprintf('★ 最大有效不饱和信号 (DNmax): %.6f\n', dn_max);
fprintf('★ 物理暗偏置本底 (DNpedestal): %.6f\n', dn_pedestal);
fprintf('★ 均方根时间噪声 (sigma_noise): %.6f\n', noise_sigma);
fprintf('★ 最终计算动态范围 (Dynamic Range): %.2f dB\n', system_dr);
disp('==================================================================');