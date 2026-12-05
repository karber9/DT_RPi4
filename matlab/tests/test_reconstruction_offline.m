[fileName, folder] = uigetfile('*.csv', 'Wybierz sender.csv z Raspberry Pi');
if isequal(fileName, 0)
    disp('Anulowano wybor pliku.');
    return;
end
csvPath = fullfile(folder, fileName);

needed = {'elapsed_s', 'phase', 'publish_status', ...
    'q1_send', 'q2_send', 'q3_send'};
importOpts = detectImportOptions(csvPath);
assert(all(ismember(needed, importOpts.VariableNames)), ...
    'Wybrany CSV nie zawiera kolumn publisher.py (sender.csv).');
importOpts.SelectedVariableNames = needed;
T = readtable(csvPath, importOpts);

% Only the measurement phase, and only samples offered to the MQTT client.
keep = string(T.phase) == "measurement" & ...
       string(T.publish_status) == "accepted";
T = T(keep,:);
assert(height(T) >= 3, 'Potrzebne sa przynajmniej trzy poprawne probki pomiarowe.');

sampleTime = double(T.elapsed_s(:));
qSend = double([T.q1_send, T.q2_send, T.q3_send]);
assert(all(diff(sampleTime) > 0), 'Czasy probek nie sa rosnace.');

% Reference is the continuous sinusoidal trajectory used in THIS run.
configPath = fullfile(folder, 'config.json');
assert(isfile(configPath), ...
    'Brak config.json obok sender.csv. Skopiuj oba pliki z jednej proby.');
C = jsondecode(fileread(configPath));
P = C.config;
A = reshape(double(P.AMPLITUDES_RAD), 1, []);
omega = reshape(double(P.OMEGA_RAD_S), 1, []);
phi = reshape(double(P.PHASES_RAD), 1, []);
offset = reshape(double(P.OFFSETS_RAD), 1, []);
assert(numel(A) == 3 && numel(omega) == 3 && ...
    numel(phi) == 3 && numel(offset) == 3, 'Niepoprawna konfiguracja 3-DOF.');
reference = @(t) offset + A .* sin(t(:) * omega + phi);

% We evaluate every 10 ms in the time frame of the sender's trajectory.
modelStepS = 0.01;
tModel = (sampleTime(1):modelStepS:sampleTime(end)).';
qRef = reference(tModel);

% Controlled experiment settings (NOT measured network delays).
interpDelayS = 0.06;   % 60 ms deliberate playback delay in LINEAR mode
maxPredictS = 0.10;   % 100 ms prediction horizon

% Baseline assumes zero network delay: t_available == t_sample.
% We still prevent look-ahead at EVERY query instant.
tAvailable = sampleTime;
methods = ["ZOH", "LINEAR", "PREDICT"];
results = struct();
rmseLive = zeros(3,3);
rmseShape = zeros(3,3);
maxLive = zeros(3,3);

for k = 1:numel(methods)
    method = methods(k);
    [q, meta] = reconstruct_angles(sampleTime, tAvailable, qSend, ...
        tModel, method, 'InterpDelayS', interpDelayS, ...
        'MaxPredictS', maxPredictS);

    % Physical-time comparison: no shifting away interpolation latency.
    valid = meta.has_sample;
    liveErr = q(valid,:) - qRef(valid,:);
    rmseLive(k,:) = sqrt(mean(liveErr.^2, 1));
    maxLive(k,:) = max(abs(liveErr), [], 1);

    % Secondary metric: shape error at the reconstructed target time.
    % LINEAR uses t - playback delay; ZOH and PREDICT use t.
    qTargetRef = reference(meta.target_time_s);
    shapeErr = q(valid,:) - qTargetRef(valid,:);
    rmseShape(k,:) = sqrt(mean(shapeErr.^2, 1));

    results.(char(method)).q = q;
    results.(char(method)).info = meta;
end

summaryTable = table(methods.', rmseLive(:,1), rmseLive(:,2), ...
    rmseLive(:,3), maxLive(:,1), maxLive(:,2), maxLive(:,3), ...
    rmseShape(:,1), rmseShape(:,2), rmseShape(:,3), ...
    'VariableNames', {'Method', 'RMSE_q1_rad', 'RMSE_q2_rad', ...
    'RMSE_q3_rad', 'MAX_q1_rad', 'MAX_q2_rad', 'MAX_q3_rad', ...
    'RMSE_shape_q1_rad', 'RMSE_shape_q2_rad', 'RMSE_shape_q3_rad'});
disp(summaryTable);

figure('Name', 'Rekonstrukcja trajektorii - przegub 1');
plot(tModel, qRef(:,1), 'k-', 'LineWidth', 1.7);
hold on;
plot(tModel, results.ZOH.q(:,1), 'b-', 'LineWidth', 1.1);
plot(tModel, results.LINEAR.q(:,1), 'r--', 'LineWidth', 1.1);
plot(tModel, results.PREDICT.q(:,1), 'g-.', 'LineWidth', 1.1);
grid on;
xlabel('Czas wzgledem poczatku proby [s]');
ylabel('Kat przegubu 1 [rad]');
legend('Referencja', 'ZOH', 'Interpolacja (60 ms)', ...
    'Predykcja (max 100 ms)', 'Location', 'best');
title('Trzy metody rekonstrukcji - OFFLINE, bez opoznienia sieci');

fprintf('\nZOH / LINEAR / PREDICT: sprawdzono %d probek, %d odczytow co 10 ms.\n', ...
    height(T), numel(tModel));
fprintf('Interpolacja rzeczywiscie uzyta w %.1f%% odczytow.\n', ...
    100 * mean(results.LINEAR.info.interpolated));
fprintf('Pozostale odczyty LINEAR korzystaja z awaryjnego ZOH.\n');
fprintf('RMSE_shape jest osobna miara: dla LINEAR dotyczy czasu t-60 ms.\n');
