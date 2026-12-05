function [q, has_sample, stale, info] = dt_receiver(action, t_sim_s)

persistent S
q = zeros(3,1);
has_sample = false;
stale = true;
info = [];
if nargin == 0
    action = 'read';
end

switch lower(char(action))
    case 'start'
        assert(isempty(S), 'DT:AlreadyStarted', ...
            'Odbiornik juz dziala. Najpierw dt_receiver(''stop'').');
        projectDir = fileparts(fileparts(mfilename('fullpath')));
        pythonExe = fullfile(projectDir, 'venv', 'Scripts', 'python.exe');
        assert(isfile(pythonExe), 'Nie znaleziono Pythona: %s', pythonExe);
        env = pyenv;
        if string(env.Status) ~= "Loaded"
            pyenv('Version', pythonExe, 'ExecutionMode', 'InProcess');
        else
            assert(strcmpi(char(env.Executable), pythonExe), ...
                'MATLAB uzywa innego Pythona. Uruchom MATLAB ponownie.');
            assert(string(env.ExecutionMode) == "InProcess", ...
                'Wymagany tryb Python InProcess. Uruchom MATLAB ponownie.');
        end
        insert(py.sys.path, int32(0), projectDir);
        py.importlib.invalidate_caches();
        % Explicitly reload the implementation module after Python refactor.
        names = {'config', 'protocol', 'csv_logger', 'receiver_core', 'receiver'};
        mods = cell(size(names));
        for k = 1:numel(names)
            mod = py.importlib.import_module(names{k});
            assert(strcmpi(char(py.getattr(mod, '__file__')), ...
                fullfile(projectDir, [names{k} '.py'])), ...
                'Modul %s pochodzi spoza projektu.', names{k});
            mods{k} = py.importlib.reload(mod);
        end
        configMod = mods{1};
        loggerMod = mods{3};
        receiverMod = mods{5};
        uuidMod = py.importlib.import_module('uuid');
        sessionId = char(py.getattr(uuidMod.uuid4(), 'hex'));
        pathMod = py.importlib.import_module('pathlib');
        outputPath = pathMod.Path(projectDir).joinpath( ...
            configMod.RESULTS_DIR, 'simulink_receiver_sessions', sessionId);
        outputPath.mkdir(pyargs('parents', true, 'exist_ok', false));
        outputDir = char(py.str(outputPath));
        logger = loggerMod.CsvLogger(pyargs( ...
            'fieldnames', receiverMod.RX_FIELDS, ...
            'queue_capacity', configMod.LOG_QUEUE_CAPACITY));
        rx = receiverMod.Receiver(logger);
        loggerStarted = false;
        try
            logger.start(fullfile(outputDir, 'receiver.csv'), pyargs( ...
                'batch_size', configMod.LOG_BATCH_SIZE, ...
                'flush_interval_s', configMod.LOG_FLUSH_INTERVAL_S));
            loggerStarted = true;
            rx.start();
        catch err
            try
                rx.close();
            catch cleanupErr
                warning('DT:Cleanup', '%s', cleanupErr.message);
            end
            if loggerStarted
                try
                    logger.close();
                catch cleanupErr
                    warning('DT:Cleanup', '%s', cleanupErr.message);
                end
            end
            rethrow(err);
        end
        S = struct('rx', rx, 'logger', logger, ...
            'outputPath', outputPath, 'sessionId', sessionId);
        S.modelRows = cell(10000,1);
        S.modelCount = 0;
        S.newCount = 0;
        S.lastRun = '';
        S.lastSeq = '';
        S.stopping = false;
        S.logSummary = [];
        info = outputDir;
        fprintf('OK: odbiornik uruchomiony, subskrypcja potwierdzona.\n');
        fprintf('Wyniki: %s\n', outputDir);

    case 'read'
        assert(~isempty(S), 'DT:NotStarted', ...
            'Najpierw wywolaj dt_receiver(''start'').');
        assert(~S.stopping, 'DT:Stopping', ...
            'Trwa zamykanie. Ponow dt_receiver(''stop'').');
        if nargin >= 2
            validateattributes(t_sim_s, {'double'}, ...
                {'scalar', 'real', 'finite', 'nonnegative'});
        end
        snapshot = S.rx.snapshot();
        has_sample = logical(snapshot{'has_sample'});
        stale = logical(snapshot{'stale'});
        if has_sample
            frame = snapshot{'frame'};
            angles = cell(frame{'angles'});
            values = cellfun(@double, angles);
            assert(numel(values) == 3 && all(isfinite(values(:))), ...
                'Niepoprawny wektor katow.');
            q = reshape(values, 3, 1);
        end
        if nargin >= 2

            runText = ''; seqText = ''; sampleText = ''; sendText = '';
            recvText = ''; recvMonoText = ''; waitText = '';
            isNew = false;
            if has_sample
                runText = char(py.str(frame{'run_id'}));
                seqText = char(py.str(frame{'seq'}));
                sampleText = char(py.str(frame{'t_sample_ns'}));
                sendText = char(py.str(frame{'t_send_ns'}));
                recvText = char(py.str(frame{'t_recv_ns'}));
                recvMonoText = char(py.str(frame{'t_recv_mono_ns'}));
                waitText = sprintf('%.17g', ...
                    double(snapshot{'time_since_selected_rx_s'}));
                isNew = ~strcmp(runText, S.lastRun) || ~strcmp(seqText, S.lastSeq);
            end
            readMonoText = char(py.str(snapshot{'t_read_mono_ns'}));
            row = sprintf(['%.0f,%.17g,%d,%d,%d,%s,%s,%s,%s,%s,%s,%s,%s,' ...
                '%.17g,%.17g,%.17g\n'], ...
                S.modelCount + 1, t_sim_s, has_sample, stale, isNew, ...
                runText, seqText, sampleText, sendText, recvText, ...
                recvMonoText, readMonoText, waitText, q(1), q(2), q(3));
            if S.modelCount == numel(S.modelRows)
                S.modelRows(end+10000,1) = {[]};
            end
            S.modelRows{S.modelCount + 1} = row;
            S.modelCount = S.modelCount + 1;
            S.newCount = S.newCount + double(isNew);
            if has_sample
                S.lastRun = runText;
                S.lastSeq = seqText;
            end
        end

        if nargout >= 4
            info = snapshot;
        end

    case 'history'

        assert(~isempty(S), 'DT:NotStarted', ...
            'Najpierw wywolaj dt_receiver(''start'').');
        assert(~S.stopping, 'DT:Stopping', ...
            'Trwa zamykanie. Ponow dt_receiver(''stop'').');
        assert(nargin == 1, 'DT:HistoryArgs', ...
            'Wywolaj dt_receiver(''history'') bez czasu symulacji.');
        info = readReceiverHistory(S.rx);

    case 'status'
        assert(~isempty(S), 'DT:NotStarted', 'Odbiornik nie dziala.');
        info = S.rx.status();

    case 'stop'
        if isempty(S)
            return
        end

        S.stopping = true;
        S.rx.close();
        if isempty(S.logSummary)
            S.logSummary = S.logger.close();
        end
        logSummary = S.logSummary;
        state = S.rx.status();
        complete = logical(logSummary{'complete'}) && ...
            double(state{'unlogged_records'}) == 0 && ...
            double(logSummary{'written'}) == double(state{'received'}) && ...
            isempty(char(state{'logging_error'}));
        modelLogPath = fullfile(char(py.str(S.outputPath)), 'model_updates.csv');
        writeModelLog(modelLogPath, S.modelRows, S.modelCount);
        modelSummary = py.dict(pyargs( ...
            'rows_written', py.int(S.modelCount), ...
            'distinct_samples_read', py.int(S.newCount), ...
            'saved', true, ...
            'measurement_point', 'receiver.snapshot in model read call', ...
            'clock', 'Python time.perf_counter_ns on receiver PC', ...
            'buffering', 'RAM until stop; process crash loses model rows'));
        summary = py.dict(pyargs( ...
            'receiver_session_id', S.sessionId, ...
            'receiver', state, 'logging', logSummary, ...
            'reception_log_complete', complete, ...
            'model_log', modelSummary, ...
            'final_snapshot', S.rx.snapshot()));
        outputPath = S.outputPath;
        jsonMod = py.importlib.import_module('json');
        summaryText = jsonMod.dumps(summary, ...
            pyargs('indent', int32(2), 'allow_nan', false));
        outputPath.joinpath('receiver_summary.json').write_text( ...
            summaryText, pyargs('encoding', 'utf-8'));
        info = summary;
        fprintf('Odbiornik zamkniety. Odebrane: %d; zapisane: %d; kompletny log: %d\n', ...
            double(state{'received'}), double(logSummary{'written'}), complete);
        fprintf('Log modelu: %d odczytow; %d roznych probek.\n', ...
            S.modelCount, S.newCount);
        fprintf('Plik: %s\n', modelLogPath);
        % Preserve S on write failure so stop can be retried without losing rows.
        S = [];
        if ~complete
            warning('DT:IncompleteLog', ...
                'Log odbioru niekompletny. Sprawdz receiver_summary.json.');
        end

    otherwise
        error('DT:UnknownAction', 'Dostepne polecenia: start, read, history, status, stop.');
end
end

function writeModelLog(path, rows, count)

[fid, message] = fopen(path, 'w');
assert(fid ~= -1, 'DT:ModelLogOpen', 'Nie mozna zapisac logu: %s', message);
guard = onCleanup(@closeFile);
fprintf(fid, ['read_index,t_sim_s,has_sample,stale,is_new,run_id,seq,' ...
    't_sample_ns,t_send_ns,t_recv_ns,t_recv_mono_ns,t_read_mono_ns,' ...
    'rx_to_read_s,q1,q2,q3\n']);
for k = 1:count
    fprintf(fid, '%s', rows{k});
end
[message, errnum] = ferror(fid);
assert(errnum == 0, 'DT:ModelLogWrite', 'Blad zapisu logu: %s', message);
% Close and check the flush result
closeStatus = fclose(fid);

fid = -1;
clear guard
assert(closeStatus == 0, 'DT:ModelLogClose', 'Blad zamykania logu modelu.');

    function closeFile()
        
        if fid ~= -1
            fclose(fid);
            fid = -1;
        end
    end
end

function hist = readReceiverHistory(rx)
% Snapshot of up to five selected frames. Oldest first, newer last.

maxSamples = 5;  % Keep in sync with receiver_core.HISTORY_CAPACITY.
frames = cell(rx.history());
n = numel(frames);
assert(n <= maxSamples, 'DT:HistoryCapacity', ...
    'Historia jest dluzsza niz pojemnosc mostu MATLAB.');

hist = struct();
hist.count = n;
hist.q_rad = nan(3, maxSamples);
hist.t_sample_rel_s = nan(1, maxSamples);
hist.rx_age_s = nan(1, maxSamples);
hist.seq_text = cell(1, maxSamples);
hist.run_id_text = cell(1, maxSamples);
hist.t_sample_ns_text = cell(1, maxSamples);
hist.t_recv_mono_ns_text = cell(1, maxSamples);


timeMod = py.importlib.import_module('time');
nowNs = timeMod.perf_counter_ns();
operatorMod = py.importlib.import_module('operator');
hist.t_read_mono_ns_text = char(py.str(nowNs));

if n == 0
    return
end
latestSampleNs = frames{n}{'t_sample_ns'};
for k = 1:n
    frame = frames{k};
    angles = cell(frame{'angles'});
    values = cellfun(@double, angles);
    assert(numel(values) == 3 && all(isfinite(values(:))), ...
        'DT:HistoryAngles', 'Niepoprawne katy w historii.');
    hist.q_rad(:,k) = values(:);
    hist.seq_text{k} = char(py.str(frame{'seq'}));
    hist.run_id_text{k} = char(py.str(frame{'run_id'}));
    hist.t_sample_ns_text{k} = char(py.str(frame{'t_sample_ns'}));
    hist.t_recv_mono_ns_text{k} = char(py.str(frame{'t_recv_mono_ns'}));

    deltaSampleNs = operatorMod.sub(frame{'t_sample_ns'}, latestSampleNs);
    deltaRecvNs = operatorMod.sub(nowNs, frame{'t_recv_mono_ns'});
    hist.t_sample_rel_s(k) = double(deltaSampleNs) * 1e-9;
    hist.rx_age_s(k) = double(deltaRecvNs) * 1e-9;
end
end
