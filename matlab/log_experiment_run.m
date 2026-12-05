function record = log_experiment_run(out, sessionDir, filterOn, phase)

if nargin < 4 || strlength(string(phase)) == 0
    phase = "PILOT";
end
validateattributes(filterOn, {'double','logical'}, ...
    {'scalar','real','finite','integer','>=',0,'<=',1});
assert(ischar(sessionDir) || isstring(sessionDir), 'DT:SessionPath', ...
    'Podaj katalog sesji z logami LIVE.');
assert((ischar(phase) || isstring(phase)) && isscalar(string(phase)), ...
    'DT:Phase', 'Etykieta fazy musi byc pojedynczym napisem.');
phase = strtrim(string(phase));
assert(strlength(phase) > 0 && ~contains(phase, newline), ...
    'DT:Phase', 'Podaj niepusta etykiete bez znaku nowej linii.');

sessionDir = char(sessionDir);
assert(isfolder(sessionDir), 'DT:MissingSession', ...
    'Nie istnieje katalog sesji: %s', sessionDir);
[sessionsDir, sessionId] = fileparts(sessionDir);
[resultsDir, sessionsName] = fileparts(sessionsDir);
assert(strcmp(sessionsName,'simulink_receiver_sessions'), ...
    'DT:SessionLayout', ...
    'Oczekiwany katalog results/simulink_receiver_sessions/<session_id>.');
assert(~isempty(regexp(sessionId, '^[0-9a-fA-F]{32}$', 'once')), ...
    'DT:SessionId', 'Niepoprawny identyfikator katalogu sesji.');

reconstructionFile = fullfile(sessionDir, 'reconstruction_updates.csv');
receiverFile = fullfile(sessionDir, 'receiver.csv');
receiverSummaryFile = fullfile(sessionDir, 'receiver_summary.json');
clockFile = fullfile(sessionDir, 'reconstruction_clock.json');
assert(isfile(reconstructionFile) && isfile(receiverFile) && ...
    isfile(receiverSummaryFile) && isfile(clockFile), ...
    'DT:MissingSessionFiles', 'W katalogu brakuje logow LIVE.');

filterCheck = verify_lpf_run(out, sessionDir, double(filterOn));
T = readtable(reconstructionFile, 'TextType','string');
S = jsondecode(fileread(receiverSummaryFile));
clock = jsondecode(fileread(clockFile));
assert(height(T) > 0 && height(T) == double(S.model_log.rows_written), ...
    'DT:RowCount', 'Niezgodna liczba odczytow w logach.');
assert(logical(S.reception_log_complete), ...
    'DT:IncompleteReception', 'Log odbiornika jest niekompletny.');
assert(all(isfinite([T.q1_out,T.q2_out,T.q3_out]),'all'), ...
    'DT:OutputNonfinite','Rekonstrukcja zawiera NaN/Inf.');
assert(all(ismember(T.used_method, ["ZOH","LINEAR","PREDICT"])), ...
    'DT:MethodLabel', 'Nieznana metoda wykonana.');

modes = unique(double(T.mode));
assert(numel(modes)==1 && ismember(modes, 0:2), ...
    'DT:MixedModes','W jednym przebiegu wystepuje wiele metod.');
mode = modes(1);
methodNames = ["ZOH","LINEAR","PREDICT"];
method = methodNames(mode+1);
assert(all(T.requested_method == method), ...
    'DT:MethodMismatch','Tryb i etykiety w CSV nie sa zgodne.');

hasSample = T.has_sample == 1;
stale = T.stale == 1;
fresh = hasSample & ~stale;
nFresh = nnz(fresh);
assert(nFresh > 0, 'DT:NoFreshData', ...
    'Brak aktualnych probek: tej sesji nie zapisujemy jako poprawnego testu.');
actualUses = nnz(fresh & T.used_method == method);
if mode == 0
    fallback = 0;   % ZOH is the requested method, not a fallback
else
    fallback = nnz(fresh & T.used_method == "ZOH");
end
assert(actualUses + fallback == nFresh, 'DT:UnexpectedMethod', ...
    'Nieoczekiwana metoda w aktualnych odczytach.');

raw = double([T.q1_out, T.q2_out, T.q3_out]);
filtered = [double(out.sim_q1.Data(:)), double(out.sim_q2.Data(:)), ...
    double(out.sim_q3.Data(:))];
contiguousFresh = fresh(1:end-1) & fresh(2:end);
rawStep = vecnorm(diff(raw,1,1),2,2);
filteredStep = vecnorm(diff(filtered,1,1),2,2);
if any(contiguousFresh)
    meanStepRaw = mean(rawStep(contiguousFresh));
    meanStepFiltered = mean(filteredStep(contiguousFresh));
else
    meanStepRaw = NaN;
    meanStepFiltered = NaN;
end


opts = detectImportOptions(receiverFile, 'TextType','string');
opts = setvartype(opts, 't_recv_mono_ns', 'string');
R = readtable(receiverFile, opts);
R = R(R.selection == "selected",:);
assert(height(R) == double(S.receiver.selected), ...
    'DT:ReceiverSelection', 'Niezgodna liczba wybranych ramek.');
if height(R) >= 2
    [wholeSeconds, nanoseconds] = parseNsText(R.t_recv_mono_ns);
    interarrivalMs = 1000*diff(wholeSeconds) + 1e-6*diff(nanoseconds);
    assert(all(interarrivalMs >= 0), 'DT:ReceiverClock', ...
        'Znaczniki odbioru nie sa uporzadkowane.');
    meanInterarrivalMs = mean(interarrivalMs);
    stdInterarrivalMs = std(interarrivalMs);
    p95InterarrivalMs = localPercentile(interarrivalMs, 95);
else
    meanInterarrivalMs = NaN;
    stdInterarrivalMs = NaN;
    p95InterarrivalMs = NaN;
end

rxAgeMs = 1000*double(T.rx_to_read_s(fresh));
processingMs = 1000*double(T.reconstruction_compute_s(fresh));
assert(all(isfinite(rxAgeMs)) && all(isfinite(processingMs)) && ...
    all(rxAgeMs >= 0) && all(processingMs >= 0), ...
    'DT:LocalTiming','Niepoprawne lokalne czasy Windows.');

nowUtc = datetime('now','TimeZone','UTC');
nowUtc.Format = "yyyy-MM-dd'T'HH:mm:ss'Z'";
createdUtc = string(nowUtc);

record = table( ...
    string(sessionId), createdUtc, phase, string(clock.anchor_run_id), ...
    mode, method, double(filterOn), 50, ...
    1000*double(clock.interp_delay_s), 1000*double(clock.max_predict_s), ...
    height(T), double(S.receiver.received), double(S.receiver.selected), ...
    double(S.model_log.distinct_samples_read), ...
    nnz(~hasSample), nnz(hasSample & stale), nFresh, ...
    actualUses, 100*actualUses/nFresh, fallback, 100*fallback/nFresh, ...
    nnz(fresh & T.reason == "no_bracketing_samples"), ...
    nnz(fresh & T.reason == "prediction_horizon_exceeded"), ...
    double(S.receiver.duplicates), double(S.receiver.out_of_order), ...
    meanInterarrivalMs, stdInterarrivalMs, p95InterarrivalMs, ...
    median(rxAgeMs), localPercentile(rxAgeMs, 95), ...
    median(processingMs), localPercentile(processingMs,95), ...
    meanStepRaw, meanStepFiltered, filterCheck.max_abs_error_rad, ...
    filterCheck.rmse_vs_expected_rad, ...
    NaN, NaN, NaN, ...
    "REFERENCE_NOT_YET_ALIGNED", "CLOCK_OFFSET_NOT_ESTIMATED", ...
    'VariableNames', { ...
    'session_id','created_utc','phase','run_id', ...
    'mode','requested_method','filter_on','filter_tau_ms', ...
    'interp_buffer_ms','predict_horizon_ms', ...
    'model_reads','rx_received','rx_selected','distinct_samples_read', ...
    'model_reads_no_sample','model_reads_stale','model_reads_fresh', ...
    'method_used_fresh','method_used_pct_fresh','fallback_fresh', ...
    'fallback_pct_fresh','fallback_no_bracket','fallback_predict_horizon', ...
    'rx_duplicates','rx_out_of_order', ...
    'rx_interarrival_mean_ms','rx_interarrival_std_ms', ...
    'rx_interarrival_p95_ms','rx_selected_age_at_read_median_ms', ...
    'rx_selected_age_at_read_p95_ms', ...
    'pre_simscape_processing_median_ms','pre_simscape_processing_p95_ms', ...
    'mean_angle_step_raw_fresh_rad','mean_angle_step_filtered_fresh_rad', ...
    'lpf_formula_max_error_rad','lpf_formula_rmse_rad', ...
    'rmse_current_reference_rad','rmse_shifted_reference_rad', ...
    'e2e_motion_latency_ms','reference_metrics_status','clock_status' ...
    });

summaryPath = fullfile(resultsDir, 'experiment_summary.csv');
if isfile(summaryPath)
    csvOpts = detectImportOptions(summaryPath, 'TextType','string');
    textColumns = {'session_id','created_utc','phase','run_id', ...
        'requested_method','reference_metrics_status','clock_status'};
    for j=1:numel(textColumns)
        csvOpts = setvartype(csvOpts, textColumns{j}, 'string');
    end
    numericColumns = setdiff(record.Properties.VariableNames, ...
        textColumns, 'stable');
    for j=1:numel(numericColumns)
        csvOpts = setvartype(csvOpts, numericColumns{j}, 'double');
    end
    prior = readtable(summaryPath,csvOpts);
    assert(isequal(prior.Properties.VariableNames, ...
        record.Properties.VariableNames), 'DT:SummarySchema', ...
        'Plik experiment_summary.csv ma niezgodny zestaw kolumn.');
    assert(~any(prior.session_id == string(sessionId)), ...
        'DT:SessionAlreadyLogged', ...
        'Sesja %s juz jest w experiment_summary.csv (bez duplikatow).', ...
        sessionId);
    completeTable = [prior;record];
else
    completeTable = record;
end

temporaryCsv = [tempname(resultsDir),'.csv'];
fileGuard = onCleanup(@() cleanupTemporary(temporaryCsv));
writetable(completeTable, temporaryCsv);
[ok,message] = movefile(temporaryCsv, summaryPath, 'f');
assert(ok,'DT:SummaryWrite','Nie mozna zapisac CSV: %s',message);
clear fileGuard

fprintf('\n=== ZAPIS EKSPERYMENTU: %s ===\n',char(method));
fprintf('Filtr: %s, sesja: %s\n',stringOnOff(filterOn), sessionId);
fprintf('Aktualne odczyty: %d; metoda wykonana: %d (%.2f%%)\n', ...
    nFresh, actualUses, 100*actualUses/nFresh);
fprintf('Statystyki: %s\n', summaryPath);
fprintf(['RMSE referencji i pelne opoznienie ruchu: JESZCZE NIE ', ...
    'WYZNACZONE (puste/NaN w CSV).\n']);
end

function [whole,frac] = parseNsText(values)
values = string(values(:));
whole = zeros(numel(values),1);
frac = zeros(numel(values),1);
for j=1:numel(values)
    str = char(values(j));
    assert(~isempty(str) && all(isstrprop(str,'digit')), ...
        'DT:TimestampFormat', 'Niepoprawny znacznik nanosekundowy.');
    if numel(str) > 9
        whole(j) = str2double(str(1:end-9));
        frac(j) = str2double(str(end-8:end));
    else
        frac(j) = str2double(str);
    end
end
end

function p = localPercentile(values, requested)
values = sort(double(values(:)));
if isempty(values)
    p = NaN; return;
end
ix = 1+(numel(values)-1)*requested/100;
a = floor(ix);
b = ceil(ix);
p = values(a)+(ix-a)*(values(b)-values(a));
end

function textValue = stringOnOff(filterOn)
if filterOn == 0
    textValue = 'OFF';
else
    textValue = 'ON';
end
end

function cleanupTemporary(path)
if isfile(path)
    delete(path);
end
end
