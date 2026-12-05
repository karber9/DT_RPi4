[fileName, folder] = uigetfile('*.csv', 'Wybierz sender.csv z Raspberry Pi');
if isequal(fileName, 0)
    disp('Anulowano test.');
    return;
end
csvPath = fullfile(folder, fileName);
configPath = fullfile(folder, 'config.json');
assert(isfile(configPath), 'Brak config.json w folderze sender.csv.');
assert(exist('reconstruct_angles', 'file') == 2, ...
    'Umiesc reconstruct_angles.m w katalogu matlab lub na sciezce MATLAB.');

needed = {'elapsed_s', 'phase', 'publish_status', ...
    'q1_send', 'q2_send', 'q3_send'};
importOpts = detectImportOptions(csvPath);
assert(all(ismember(needed, importOpts.VariableNames)), ...
    'Brak wymaganych kolumn w sender.csv.');
importOpts.SelectedVariableNames = needed;
T = readtable(csvPath, importOpts);
T = T(string(T.phase) == "measurement" & ...
      string(T.publish_status) == "accepted", :);
assert(height(T) >= 20, ...
    'Do badania zaburzen potrzebne jest co najmniej 20 probek pomiarowych.');

tSample = double(T.elapsed_s(:));
qSend = double([T.q1_send, T.q2_send, T.q3_send]);
assert(all(diff(tSample) > 0), 'Czasy probek musza rosnac.');
assert(all(isfinite(qSend), 'all'), 'Katy musza byc skonczone.');

C = jsondecode(fileread(configPath));
P = C.config;
A = reshape(double(P.AMPLITUDES_RAD), 1, []);
omega = reshape(double(P.OMEGA_RAD_S), 1, []);
phi = reshape(double(P.PHASES_RAD), 1, []);
offset = reshape(double(P.OFFSETS_RAD), 1, []);
assert(numel(A) == 3 && numel(omega) == 3 && ...
    numel(phi) == 3 && numel(offset) == 3, ...
    'Konfiguracja musi definiowac trajektorie 3-DOF.');
reference = @(t) offset + A .* sin(t(:) * omega + phi);

% Fixed settings shared by ALL methods and scenarios.
modelStepS = 0.01;      % 10 ms, like the Simulink fixed step
interpDelayS = 0.06;    % 60 ms deliberate playback delay
maxPredictS = 0.10;    % 100 ms maximum extrapolation horizon
randomSeed = 42;

tQuery = (tSample(1):modelStepS:tSample(end)).';
qRef = reference(tQuery);

scoreWindow = tQuery >= tSample(1) + 0.20;
nScored = nnz(scoreWindow);
assert(nScored > 0, 'Za krotki przebieg pomiarowy.');

rng(randomSeed, 'twister');
n = numel(tSample);
lossMask = false(n, 1);
nDrop = min(round(0.10 * n), n - 2);
candidates = 3:n;
chosen = candidates(randperm(numel(candidates), nDrop));
lossMask(chosen) = true;
jitterStandardNormal = randn(n, 1);

scenarios = struct( ...
    'Name', {"IDEAL", "DELAY_30MS", "JITTER", "LOSS_10PCT", "MIXED"}, ...
    'Loss', {false, false, false, true, true}, ...
    'BaseDelayS', {0, 0.030, 0.030, 0, 0.030}, ...
    'JitterStdS', {0, 0, 0.015, 0, 0.015});
methods = ["ZOH", "LINEAR", "PREDICT"];

rows = struct([]);
results = struct();
rmseQ1 = NaN(numel(scenarios), numel(methods));

for s = 1:numel(scenarios)
    cfg = scenarios(s);
    keep = true(n, 1);
    if cfg.Loss
        keep = ~lossMask;
    end

    % tAvailable is a controlled SIMULATED arrival time. Jitter is
    % identical for a given source sample in JITTER and MIXED scenarios.
    delay = cfg.BaseDelayS + cfg.JitterStdS * jitterStandardNormal;
    delay = max(delay, 0);          % negative transport delay impossible
    tKept = tSample(keep);
    qKept = qSend(keep, :);
    tAvailable = tKept + delay(keep);

    % Preserve publication order, as on one ordered TCP connection.
    % Several messages can become available at the same instant.
    tAvailable = cummax(tAvailable);
    assert(all(diff(tAvailable) >= 0));

    for k = 1:numel(methods)
        method = methods(k);
        [q, meta] = reconstruct_angles(tKept, tAvailable, qKept, ...
            tQuery, method, 'InterpDelayS', interpDelayS, ...
            'MaxPredictS', maxPredictS);

        % For a fair comparison EVERY method is scored at the same times.
        assert(all(meta.has_sample(scoreWindow)), ...
            'Brak danych po rozgrzewce: powieksz okres rozgrzewki.');
        eNow = q(scoreWindow,:) - qRef(scoreWindow,:);
        assert(all(isfinite(eNow), 'all'));
        rmseEach = sqrt(mean(eNow.^2, 1));
        maxEach = max(abs(eNow), [], 1);
        rmseAll = sqrt(mean(eNow(:).^2));
        maxAll = max(abs(eNow(:)));

        % Secondary shape fidelity metric. For LINEAR it is evaluated
        % at t - 60 ms, NOT at the current physical-time reference.
        targetRef = reference(meta.target_time_s(scoreWindow));
        eShape = q(scoreWindow,:) - targetRef;
        rmseShapeAll = sqrt(mean(eShape(:).^2));

        if method == "LINEAR"
            used = meta.interpolated(scoreWindow);
            fallback = meta.hold(scoreWindow);
        elseif method == "PREDICT"
            used = meta.predicted(scoreWindow);
            fallback = meta.hold(scoreWindow);
        else
            used = true(nScored, 1); % ZOH itself is the selected method
            fallback = false(nScored, 1);
        end

        row = struct( ...
            'Scenario', cfg.Name, 'Method', method, ...
            'Dropped', nnz(~keep), ...
            'ObservedMeanDelay_ms', mean(tAvailable - tKept) * 1000, ...
            'RMSE_Q1_rad', rmseEach(1), ...
            'RMSE_Q2_rad', rmseEach(2), ...
            'RMSE_Q3_rad', rmseEach(3), ...
            'RMSE_3J_rad', rmseAll, ...
            'MAX_3J_rad', maxAll, ...
            'RMSE_Shape_3J_rad', rmseShapeAll, ...
            'MethodUsed_pct', 100 * mean(used), ...
            'Fallback_pct', 100 * mean(fallback));
        if isempty(rows)
            rows = row;
        else
            rows(end+1) = row;
        end
        rmseQ1(s, k) = rmseEach(1);
        results.(char(cfg.Name)).(char(method)).q = q;
    end
end

summaryTable = struct2table(rows);
disp(' ');
disp('=== POROWNANIE ZOH / LINEAR / PREDICT (ten sam sygnal w scenariuszu) ===');
disp(summaryTable);
fprintf('\nOcena na tej samej osi czasu: %d odczytow co %.0f ms, po 200 ms rozgrzewki.\n', ...
    nScored, modelStepS * 1000);
fprintf('Utrata: usuniecie %.0f%% probek na poziomie aplikacji; seed = %d.\n', ...
    100 * nnz(lossMask) / n, randomSeed);
fprintf('Jitter: odchylenie standardowe losowego skladnika %.0f ms.\n', ...
    scenarios(3).JitterStdS * 1000);
fprintf('Interpolacja: bufor %.0f ms; predykcja: max %.0f ms.\n', ...
    interpDelayS * 1000, maxPredictS * 1000);
fprintf('RMSE_3J: RMSE ze wszystkich 3 katow i chwil pomiarowych.\n');
fprintf('RMSE_Shape_3J: dla LINEAR odniesienie do t - %.0f ms.\n', ...
    interpDelayS * 1000);
fprintf('To symulacja zaklocen, NIE pomiar rzeczywistego MQTT.\n');

figure('Name', 'OFFLINE - porownanie zaklocen');
tiledlayout(2, 1);
nexttile;
bar(categorical(string({scenarios.Name})), rmseQ1, 'grouped');
grid on;
ylabel('RMSE przegubu 1 [rad]');
title('Blad wzgledem AKTUALNEJ trajektorii referencyjnej');
legend('ZOH', 'Interpolacja', 'Predykcja', 'Location', 'best');

nexttile;
zoomStart = tSample(1) + 2.0;
zoomEnd = min(tSample(end), zoomStart + 2.0);
idx = tQuery >= zoomStart & tQuery <= zoomEnd;
plot(tQuery(idx), qRef(idx, 1), 'k-', 'LineWidth', 1.6);
hold on;
plot(tQuery(idx), results.MIXED.ZOH.q(idx, 1), 'b-', 'LineWidth', 1.0);
plot(tQuery(idx), results.MIXED.LINEAR.q(idx, 1), 'r--', 'LineWidth', 1.0);
plot(tQuery(idx), results.MIXED.PREDICT.q(idx, 1), 'g-.', 'LineWidth', 1.0);
grid on;
xlabel('Czas w proby [s]');
ylabel('Kat przegubu 1 [rad]');
title('Scenariusz MIXED - fragment trajektorii');
legend('Referencja', 'ZOH', 'Interpolacja', 'Predykcja', 'Location', 'best');
