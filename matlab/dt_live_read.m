function [q, has_sample, stale, details] = dt_live_read(action, mode)

persistent S
q = zeros(3,1);
has_sample = false;
stale = true;
details = [];

if ischar(action) || isstring(action)
    command = lower(char(action));
    switch command
        case 'start'
            assert(isempty(S), 'DT:LiveAlreadyStarted', ...
                'Sesja juz aktywna. Najpierw dt_live_read(''stop'').');
            [~,~,~,outputDir] = dt_receiver('start');
            S = struct();
            S.outputDir = char(outputDir);
            S.anchorSampleNs = [];    % exact Python int
            S.anchorRecvNs = [];      % exact Python int
            S.anchorRunText = '';
            S.anchorSeqText = '';
            S.anchorSampleText = '';
            S.anchorRecvText = '';
            S.cachedHistory = [];
            S.cachedKey = '';
            S.rows = cell(10000,1);
            S.count = 0;
            S.interpDelayS = 0.10;
            S.maxPredictS = 0.10;
            S.operator = py.importlib.import_module('operator');
            S.timeModule = py.importlib.import_module('time');
            fprintf('LIVE rekonstrukcja: ZOH=0, LINEAR=1, PREDICT=2.\n');
            return;

        case 'stop'
            if isempty(S)
                dt_receiver('stop');
                return;
            end
            saveError = [];
            try
                writeReconstructionLog(fullfile(S.outputDir, ...
                    'reconstruction_updates.csv'), S.rows, S.count);
                writeClockMetadata(fullfile(S.outputDir, ...
                    'reconstruction_clock.json'), S);
            catch err
                saveError = err;
            end
        
            dt_receiver('stop');
            S = [];
            if ~isempty(saveError), rethrow(saveError); end
            return;

        otherwise
            error('DT:LiveAction','Dostepne akcje: start, stop.');
    end
end

assert(~isempty(S), 'DT:LiveNotStarted', ...
    'Ustaw StartFcn na dt_live_read(''start'').');
validateattributes(action, {'double'}, ...
    {'scalar','real','finite','nonnegative'});
validateattributes(mode, {'double'}, ...
    {'scalar','real','finite','integer','>=',0,'<=',2});
t_sim_s = action;

% raw snapshot read
[q, has_sample, stale, snapshot] = dt_receiver('read', t_sim_s);
names = {'ZOH','LINEAR','PREDICT'};
details = struct('requested_method',names{mode+1}, ...
    'used_method','ZOH', 'reason','no_sample', ...
    'query_rel_s',NaN,'target_rel_s',NaN, ...
    'source_used_rel_s',NaN, 'rx_to_read_s',NaN);
runText = '';
seqText = '';
sampleText = '';
recvMonoText = '';
readMonoText = char(py.str(snapshot{'t_read_mono_ns'}));

if has_sample
    frame = snapshot{'frame'};
    runText = char(py.str(frame{'run_id'}));
    seqText = char(py.str(frame{'seq'}));
    sampleText = char(py.str(frame{'t_sample_ns'}));
    recvMonoText = char(py.str(frame{'t_recv_mono_ns'}));
    details.rx_to_read_s = double(snapshot{'time_since_selected_rx_s'});

    if isempty(S.anchorRecvNs)

        S.anchorRecvNs = frame{'t_recv_mono_ns'};
        S.anchorSampleNs = frame{'t_sample_ns'};
        S.anchorRunText = runText;
        S.anchorSeqText = seqText;
        S.anchorSampleText = sampleText;
        S.anchorRecvText = recvMonoText;
    end

    if ~strcmp(S.anchorRunText, runText)
        error('DT:LiveDifferentRun', ...
            'Zmiana run_id w tej samej sesji. Rozpocznij nowa sesje.');
    end

    details.query_rel_s = double(S.operator.sub( ...
        snapshot{'t_read_mono_ns'}, S.anchorRecvNs)) * 1e-9;
    latestSampleRelS = double(S.operator.sub( ...
        frame{'t_sample_ns'}, S.anchorSampleNs)) * 1e-9;
    details.target_rel_s = details.query_rel_s;
    if mode == 1
        details.target_rel_s = details.query_rel_s - S.interpDelayS;
    end
    details.source_used_rel_s = latestSampleRelS;

    if stale
        details.reason = 'stale_hold';
    elseif mode == 0
        details.reason = 'zoh';
    else
        key = [runText ':' seqText];
        if isempty(S.cachedHistory) || ~strcmp(S.cachedKey,key)
            [~,~,~,h] = dt_receiver('history');
            % read() and history() are separate.

            if h.count < 1 || ...
                ~strcmp(h.seq_text{h.count},seqText) || ...
                ~strcmp(h.run_id_text{h.count},runText)
                S.cachedHistory = [];
                S.cachedKey = '';
                details.reason = 'history_race_hold';
            else
          
                newestOffsetS = double(S.operator.sub( ...
                    py.int(h.t_sample_ns_text{h.count}), ...
                    S.anchorSampleNs)) * 1e-9;
                h.t_sample_rel_s(1:h.count) = ...
                    h.t_sample_rel_s(1:h.count) + newestOffsetS;
                S.cachedHistory = h;
                S.cachedKey = key;
            end
        end
        if ~isempty(S.cachedHistory)
            [qNew, methodInfo] = dt_reconstruct_history( ...
                S.cachedHistory, mode, details.query_rel_s, ...
                S.interpDelayS, S.maxPredictS);
            if all(isfinite(qNew))
                q = qNew;
                details.used_method = methodInfo.used_method;
                details.reason = methodInfo.reason;
                details.target_rel_s = methodInfo.target_rel_s;
                details.source_used_rel_s = methodInfo.source_used_rel_s;
            else
                details.reason = 'invalid_result_hold';
            end
        end
    end
end

tOutputMono = S.timeModule.perf_counter_ns();
tOutputWall = S.timeModule.time_ns();
tOutputMonoText = char(py.str(tOutputMono));
tOutputWallText = char(py.str(tOutputWall));
processingS = double(S.operator.sub( ...
    tOutputMono, snapshot{'t_read_mono_ns'})) * 1e-9;
S.count = S.count + 1;
if S.count > numel(S.rows)
    S.rows(end+10000,1) = {[]};
end
fmt = ['%d,%.17g,%d,%s,%s,%s,%d,%d,%s,%s,%s,%s,%s,%s,%s,' ...
       '%.17g,%.17g,%.17g,%.17g,%.17g,%.17g,%.17g,%.17g\n'];
S.rows{S.count} = sprintf(fmt, S.count, t_sim_s, mode, ...
    details.requested_method, details.used_method, details.reason, ...
    has_sample, stale, runText, seqText, sampleText, recvMonoText, ...
    readMonoText, tOutputMonoText, tOutputWallText, ...
    details.rx_to_read_s, processingS, details.query_rel_s, ...
    details.target_rel_s, details.source_used_rel_s, q(1), q(2), q(3));
end

function writeReconstructionLog(path, rows, count)
[fid,msg] = fopen(path,'w');
assert(fid ~= -1, 'DT:ReconstructionLogOpen', '%s', msg);
cleanup = onCleanup(@() fclose(fid));
fprintf(fid, ['read_index,t_sim_s,mode,requested_method,used_method,' ...
    'reason,has_sample,stale,run_id,seq,t_sample_ns,' ...
    't_recv_mono_ns,t_read_mono_ns,t_output_mono_ns,' ...
    't_output_wall_ns,rx_to_read_s,reconstruction_compute_s,' ...
    'win_elapsed_from_anchor_s,source_target_rel_s,' ...
    'source_used_rel_s,q1_out,q2_out,q3_out\n']);
for k = 1:count
    fprintf(fid,'%s',rows{k});
end
[msg, err] = ferror(fid);
assert(err == 0, 'DT:ReconstructionLogWrite', '%s', msg);
clear cleanup
end

function writeClockMetadata(path, S)
meta = struct();
meta.clock_mapping = ['Pi sample-time differences and Windows ' ...
    'perf_counter differences; one immutable anchor at first observed ' ...
    'frame reception. Initial one-way delay remains unknown.'];
meta.anchor_run_id = S.anchorRunText;
meta.anchor_seq = S.anchorSeqText;
meta.anchor_t_sample_ns = S.anchorSampleText;
meta.anchor_t_recv_mono_ns = S.anchorRecvText;
meta.interp_delay_s = S.interpDelayS;
meta.max_predict_s = S.maxPredictS;
meta.reconstruction_rows = S.count;
meta.measurement_point = 'dt_receiver snapshot time, before Simscape processing';
meta.warning = ['The aligned clock is NOT the true Pi current time. ' ...
    'End-to-end motion latency requires independent clock-offset ' ...
    'estimation and reference trajectory comparison.'];
[fid,msg] = fopen(path,'w');
assert(fid ~= -1, 'DT:ReconstructionMetaOpen', '%s', msg);
cleanup = onCleanup(@() fclose(fid));
fprintf(fid, '%s\n', jsonencode(meta,PrettyPrint=true));
clear cleanup
end
