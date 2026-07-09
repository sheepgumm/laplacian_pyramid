function RedInfraredTool()
    % ---------------------------------------------------------
    % 高动态红外数据智能提取与裁剪工具 - 统一GUI面板版
    % 支持: 单文件精准提取 / 文件夹批量流水线处理
    % ---------------------------------------------------------

    % 创建主窗口
    hFig = figure('Name', '红外数据智能提取工具 V2.0', 'NumberTitle', 'off', ...
                  'Position', [300, 150, 700, 650], 'MenuBar', 'none', ...
                  'ToolBar', 'none', 'Resize', 'off', 'Color', [0.94 0.94 0.94]);

    % 初始化内部数据存储
    appData = struct('mode', 1, 'inputPath', '', 'outputPath', '');
    guidata(hFig, appData);

    %% === 1. 顶部模式选择区 ===
    hModeGroup = uibuttongroup('Parent', hFig, 'Title', '1. 请选择处理模式', ...
                               'FontSize', 10, 'Position', [0.05, 0.86, 0.9, 0.11]);
    uicontrol('Parent', hModeGroup, 'Style', 'radiobutton', 'String', '处理单个文件 (.dat)', ...
              'Position', [50, 15, 200, 30], 'FontSize', 11, 'Tag', 'radioSingle');
    uicontrol('Parent', hModeGroup, 'Style', 'radiobutton', 'String', '批量处理整个文件夹', ...
              'Position', [350, 15, 200, 30], 'FontSize', 11, 'Tag', 'radioBatch');
    set(hModeGroup, 'SelectionChangedFcn', @modeChangeCallback);

    %% === 2. 路径配置区 ===
    hPathPanel = uipanel('Parent', hFig, 'Title', '2. 数据路径配置', ...
                         'FontSize', 10, 'Position', [0.05, 0.68, 0.9, 0.16]);
    
    % 输入路径
    uicontrol('Parent', hPathPanel, 'Style', 'pushbutton', 'String', '选择输入...', ...
              'Position', [15, 45, 100, 30], 'Callback', @selectInputCallback);
    hInputText = uicontrol('Parent', hPathPanel, 'Style', 'edit', 'String', '请选择输入文件或文件夹...', ...
                           'Position', [125, 45, 480, 30], 'HorizontalAlignment', 'left', 'Enable', 'inactive');
    
    % 输出路径
    uicontrol('Parent', hPathPanel, 'Style', 'pushbutton', 'String', '选择输出...', ...
              'Position', [15, 10, 100, 30], 'Callback', @selectOutputCallback);
    hOutputText = uicontrol('Parent', hPathPanel, 'Style', 'edit', 'String', '请选择保存数据的文件夹...', ...
                            'Position', [125, 10, 480, 30], 'HorizontalAlignment', 'left', 'Enable', 'inactive');

    %% === 3. 参数设置区 ===
    hParamPanel = uipanel('Parent', hFig, 'Title', '3. 智能裁剪参数设置', ...
                          'FontSize', 10, 'Position', [0.05, 0.44, 0.9, 0.22]);
    
    bgc = get(hParamPanel, 'BackgroundColor');
    
    uicontrol('Parent', hParamPanel, 'Style', 'text', 'String', '需要保留的完整帧数:', ...
              'Position', [15, 80, 220, 25], 'HorizontalAlignment', 'right', 'BackgroundColor', bgc);
    hEditFrames = uicontrol('Parent', hParamPanel, 'Style', 'edit', 'String', '100', ...
                            'Position', [245, 85, 80, 25]);

    uicontrol('Parent', hParamPanel, 'Style', 'text', 'String', '裁去【每一帧】开头的前 N 行:', ...
              'Position', [340, 80, 200, 25], 'HorizontalAlignment', 'right', 'BackgroundColor', bgc);
    hEditRows = uicontrol('Parent', hParamPanel, 'Style', 'edit', 'String', '0', ...
                          'Position', [550, 85, 80, 25]);

    uicontrol('Parent', hParamPanel, 'Style', 'text', 'String', '裁去【每一行】最前 N 字节:', ...
              'Position', [15, 30, 220, 25], 'HorizontalAlignment', 'right', 'BackgroundColor', bgc);
    hEditFirstB = uicontrol('Parent', hParamPanel, 'Style', 'edit', 'String', '0', ...
                            'Position', [245, 35, 80, 25]);

    uicontrol('Parent', hParamPanel, 'Style', 'text', 'String', '裁去【每一行】最后 N 字节:', ...
              'Position', [340, 30, 200, 25], 'HorizontalAlignment', 'right', 'BackgroundColor', bgc);
    hEditLastB = uicontrol('Parent', hParamPanel, 'Style', 'edit', 'String', '0', ...
                           'Position', [550, 35, 80, 25]);

    %% === 4. 执行与日志区 ===
    hStartBtn = uicontrol('Parent', hFig, 'Style', 'pushbutton', 'String', '▶ 开始处理数据', ...
                          'FontSize', 12, 'FontWeight', 'bold', 'ForegroundColor', [1 1 1], ...
                          'BackgroundColor', [0.2 0.6 0.2], 'Position', [0.35 * 700, 0.35 * 650, 200, 40], ...
                          'Callback', @runCoreProcess);
    
    uicontrol('Parent', hFig, 'Style', 'text', 'String', '执行日志与状态:', ...
              'Position', [0.05*700, 0.3*650, 150, 20], 'HorizontalAlignment', 'left');
    
    hLogBox = uicontrol('Parent', hFig, 'Style', 'listbox', 'String', {'欢迎使用红外数据智能提取工具！'; '请配置路径和参数后点击开始...'}, ...
                        'Position', [0.05*700, 0.05*650, 0.9*700, 0.24*650], 'FontSize', 10);

    %% ================= 核心回调函数区 =================
    
    % 向列表框追加日志的辅助函数
    function logMsg(msg)
        currentLogs = get(hLogBox, 'String');
        timeStr = datestr(now, 'HH:MM:SS');
        newLog = sprintf('[%s] %s', timeStr, msg);
        currentLogs{end+1} = newLog;
        set(hLogBox, 'String', currentLogs);
        set(hLogBox, 'Value', length(currentLogs)); % 自动滚动到底部
        drawnow; % 强制刷新GUI界面
    end

    function modeChangeCallback(~, event)
        data = guidata(hFig);
        if strcmp(get(event.NewValue, 'Tag'), 'radioSingle')
            data.mode = 1;
        else
            data.mode = 2;
        end
        % 重置输入路径显示
        data.inputPath = '';
        set(hInputText, 'String', '请选择输入文件或文件夹...');
        guidata(hFig, data);
    end

    function selectInputCallback(~, ~)
        data = guidata(hFig);
        if data.mode == 1 % 单文件
            [fileName, filePath] = uigetfile('*.dat', '请选择原始数据文件 (.dat)');
            if isequal(fileName, 0), return; end
            data.inputPath = fullfile(filePath, fileName);
            set(hInputText, 'String', data.inputPath);
            % 智能建议输出路径
            if isempty(data.outputPath)
                data.outputPath = filePath;
                set(hOutputText, 'String', data.outputPath);
            end
        else % 文件夹
            folderPath = uigetdir(pwd, '请选择包含 .dat 文件的文件夹');
            if isequal(folderPath, 0), return; end
            data.inputPath = folderPath;
            set(hInputText, 'String', data.inputPath);
            if isempty(data.outputPath)
                data.outputPath = folderPath;
                set(hOutputText, 'String', data.outputPath);
            end
        end
        guidata(hFig, data);
    end

    function selectOutputCallback(~, ~)
        data = guidata(hFig);
        folderPath = uigetdir(pwd, '请选择处理后数据的保存文件夹');
        if isequal(folderPath, 0), return; end
        data.outputPath = folderPath;
        set(hOutputText, 'String', data.outputPath);
        guidata(hFig, data);
    end

    function runCoreProcess(~, ~)
        data = guidata(hFig);
        
        % 1. 基本校验
        if isempty(data.inputPath)
            errordlg('请先配置输入路径！', '错误'); return;
        end
        if isempty(data.outputPath)
            errordlg('请先配置输出路径！', '错误'); return;
        end
        
        % 2. 读取参数
        params.frames = round(str2double(get(hEditFrames, 'String')));
        params.rows   = round(str2double(get(hEditRows, 'String')));
        params.firstB = round(str2double(get(hEditFirstB, 'String')));
        params.lastB  = round(str2double(get(hEditLastB, 'String')));
        
        if any(isnan([params.frames, params.rows, params.firstB, params.lastB]))
            errordlg('参数格式错误，请输入有效的整数！', '错误'); return;
        end

        % 锁定按钮防止重复点击
        set(hStartBtn, 'Enable', 'off', 'String', '处理中...');
        set(hLogBox, 'String', {'--- 开始新的任务 ---'});
        drawnow;
        
        try
            if data.mode == 1
                % ============ 单文件处理逻辑 ============
                logMsg(['处理单文件: ', data.inputPath]);
                [~, name, ext] = fileparts(data.inputPath);
                outName = fullfile(data.outputPath, [name, '_cleaned', ext]);
                
                process_data(data.inputPath, outName, params, @logMsg);
                
                logMsg('单个文件处理完美结束！');
                
            else
                % ============ 批量处理逻辑 ============
                fileList = dir(fullfile(data.inputPath, '*.dat'));
                if isempty(fileList)
                    error('选定的输入文件夹中没有找到任何 .dat 文件！');
                end
                logMsg(['检测到 ', num2str(length(fileList)), ' 个文件待处理。']);
                
                for idx = 1:length(fileList)
                    inName = fullfile(data.inputPath, fileList(idx).name);
                    [~, name, ext] = fileparts(fileList(idx).name);
                    outName = fullfile(data.outputPath, [name, '_cleaned', ext]);
                    
                    logMsg(['正在处理 (', num2str(idx), '/', num2str(length(fileList)), '): ', fileList(idx).name]);
                    process_data(inName, outName, params, @logMsg);
                end
                
                logMsg('全部批量处理任务完美结束！');
            end
        catch ME
            logMsg(['❌ 发生错误: ', ME.message]);
            errordlg(ME.message, '运行报错');
        end
        
        % 恢复按钮状态
        set(hStartBtn, 'Enable', 'on', 'String', '▶ 开始处理数据');
    end

    % ================= 核心数据处理函数 (抽取自原代码) =================
    function process_data(inFile, outFile, p, logFcn)
        fid = fopen(inFile, 'r', 'b');
        if fid == -1, error('无法打开文件，请检查是否被占用。'); end
        rawData = fread(fid, inf, '*uint8')'; 
        fclose(fid);
        
        % 找行头 FDFD 7F7F 7F7F
        header_pattern = uint8([253, 253, 127, 127, 127, 127]);
        row_indices = strfind(rawData, header_pattern);
        
        if isempty(row_indices)
            error('未找到行头(FDFD7F7F7F7F)，该文件可能格式不符！');
        end
        
        % 推断行长
        if length(row_indices) > 1
            std_row_len = mode(diff(row_indices)); 
        else
            std_row_len = length(rawData) - row_indices(1) + 1;
        end
        
        % 找帧起始 0000
        frame_starts = [];
        for i = 1:length(row_indices)
            pos = row_indices(i);
            if pos + 9 <= length(rawData)
                if rawData(pos + 8) == 0 && rawData(pos + 9) == 0
                    frame_starts(end+1) = i; 
                end
            end
        end
        
        num_found_frames = length(frame_starts);
        if num_found_frames == 0
            error('找到了行头，但未找到符合 0000 标识的帧起始行！');
        end
        
        keep_frames = min(p.frames, num_found_frames);
        if p.frames > num_found_frames
            logFcn(['警告: 仅找到 ', num2str(num_found_frames), ' 帧，将处理所有帧。']);
        end
        
        row_data_cell = cell(length(row_indices), 1);
        valid_row_count = 0;
        
        % 遍历裁剪
        for f = 1:keep_frames
            start_row_idx = frame_starts(f);
            if f < num_found_frames
                end_row_idx = frame_starts(f+1) - 1;
            else
                end_row_idx = length(row_indices);
            end
            
            actual_start_row = start_row_idx + p.rows;
            if actual_start_row > end_row_idx, continue; end
            
            for r = actual_start_row : end_row_idx
                pos_start = row_indices(r);
                pos_end = pos_start + std_row_len - 1;
                if pos_end > length(rawData), pos_end = length(rawData); end
                
                row_length = pos_end - pos_start + 1;
                if row_length > (p.firstB + p.lastB)
                    keep_start = pos_start + p.firstB;
                    keep_end   = pos_end - p.lastB;
                    
                    valid_row_count = valid_row_count + 1;
                    row_data_cell{valid_row_count} = rawData(keep_start : keep_end);
                end
            end
        end
        
        if valid_row_count == 0
            error('提取到的有效数据为空，请检查裁剪参数。');
        end
        
        output_data = [row_data_cell{1:valid_row_count}];
        
        fidOut = fopen(outFile, 'w', 'b');
        if fidOut == -1, error('无法创建输出文件。'); end
        fwrite(fidOut, output_data, 'uint8');
        fclose(fidOut);
        
        logFcn(['完成，提取了 ', num2str(valid_row_count), ' 行有效数据。']);
    end
end