% =========================================================================
% 独立脚本：专为红外探测器大端 RAW 裸数据 (.bin/.dat) 设计的 3D 可视化
% =========================================================================
clear; clc; close all;

% 1. 弹出文件选择框
disp('等待用户选择文件...');
[fileName, pathName] = uigetfile({'*.bin;*.dat;*.raw', '大端裸数据文件 (*.bin, *.dat, *.raw)'; ...
                                  '*.mat', 'MATLAB 矩阵数据 (*.mat)'; ...
                                  '*.*', '所有文件 (*.*)'}, '请选择需要 3D 可视化的文件');

if isequal(fileName, 0)
    disp('用户取消了选择。');
    return;
end

fullFilePath = fullfile(pathName, fileName);
[~, ~, ext] = fileparts(fileName);
disp(['正在加载文件: ', fileName]);

% 2. 核心读取逻辑
if any(strcmpi(ext, {'.bin', '.dat', '.raw'}))
    % --- 针对裸数据的处理 ---
    % 弹出对话框确认宽高，因为裸数据没有文件头
    prompt = {'请输入图像宽度 (Width):', '请输入图像高度 (Height):'};
    dlgtitle = '设置 RAW 图像尺寸';
    dims = [1 50];
    definput = {'640', '512'}; % 默认尺寸设为你常用的 640x512
    answer = inputdlg(prompt, dlgtitle, dims, definput);
    
    if isempty(answer)
        disp('已取消输入尺寸。');
        return;
    end
    img_w = str2double(answer{1});
    img_h = str2double(answer{2});
    
    % 打开文件，'ieee-be' 极其关键，代表 Big-Endian (大端模式)
    fid = fopen(fullFilePath, 'r', 'ieee-be');
    if fid == -1
        error('无法打开文件，请检查路径。');
    end
    
    % 以 uint16 格式读取，并直接转换为 double 精度用于计算和画图
    % 注意：fread 是按列读取的，所以尺寸矩阵写 [img_w, img_h]
    rawData = fread(fid, [img_w, img_h], 'uint16=>double');
    fclose(fid);
    
    % 矩阵转置：将 [宽 x 高] 转置为标准的 MATLAB 图像矩阵 [高 x 宽]
    imgData = rawData'; 
    disp('大端裸数据读取成功！');
    
elseif strcmpi(ext, '.mat')
    % --- 兼容之前的 .mat 文件读取 ---
    dataStruct = load(fullFilePath);
    varNames = fieldnames(dataStruct);
    imgData = double(dataStruct.(varNames{1}));
    disp(['MAT 文件读取成功，变量名: ', varNames{1}]);
else
    error('不支持的文件格式。请选择 .bin, .dat, .raw 或 .mat 文件。');
end

% 3. 获取图像最终尺寸
[h, w] = size(imgData);
disp(['准备渲染的矩阵尺寸: ', num2str(w), ' (宽) x ', num2str(h), ' (高)']);

% 4. 生成空间网格坐标
[X, Y] = meshgrid(1:w, 1:h);

% 5. 绘图自适应降采样处理（防止网格线过密导致全黑）
if w > 800
    step = 8;
elseif w > 400
    step = 4;
elseif w > 200
    step = 2;
else
    step = 1;
end
disp(['自适应网格降采样步长设为: ', num2str(step)]);

X_sub = X(1:step:end, 1:step:end);
Y_sub = Y(1:step:end, 1:step:end);
Z_sub = imgData(1:step:end, 1:step:end);

% 6. 创建画布并绘制 3D 表面图
figure('Color', 'w', 'Position', [150, 150, 900, 600]);
h_surf = surf(X_sub, Y_sub, Z_sub);

% 7. 视觉效果美化设定
colormap(jet);               % 使用 Jet 伪彩色映射
shading faceted;             % faceted: 显示彩色面片+黑色网格边界

% 设置初始视角 [方位角, 俯视角]
view(-35, 45); 

% 8. 坐标轴与标题标注
xlabel('Spatial X', 'FontSize', 12, 'FontWeight', 'bold');
ylabel('Spatial Y', 'FontSize', 12, 'FontWeight', 'bold');
zlabel('16-bit DN Value', 'FontSize', 12, 'FontWeight', 'bold');

% 使用 Interpreter='none' 防止文件名中的下划线变成下标
title(['Raw Data 3D Surface: ', fileName], ...
      'FontSize', 14, 'FontWeight', 'bold', 'Interpreter', 'none');

% 限制 XY 坐标轴范围，紧贴图像尺寸
xlim([1 w]);
ylim([1 h]);
grid on;
set(gca, 'FontSize', 11, 'LineWidth', 1);

disp('渲染完成！您可以按住鼠标拖动图表来自由旋转 3D 视角。');