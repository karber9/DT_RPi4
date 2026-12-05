function metrics = verify_lpf_run(out, sessionDir, filterOn)

validateattributes(filterOn, {'double','logical'}, ...
    {'scalar','real','finite'});
assert(filterOn == 0 || filterOn == 1, 'DT:FilterMode', ...
    'filterOn musi byc rowne 0 albo 1.');
assert(ischar(sessionDir) || isstring(sessionDir), 'DT:SessionPath', ...
    'Podaj sciezke katalogu sesji.');
file = fullfile(char(sessionDir), 'reconstruction_updates.csv');
assert(isfile(file), 'DT:ReconstructionLogMissing', ...
    'Nie znaleziono pliku: %s', file);

T = readtable(file, 'TextType', 'string');
n = height(T);
assert(n > 0, 'DT:EmptyLog', 'CSV nie zawiera odczytow.');
raw = double([T.q1_out, T.q2_out, T.q3_out]);
tCsv = double(T.t_sim_s(:));
tModel = double(out.tout(:));
assert(n == numel(tModel), 'DT:DifferentLengths', ...
    'CSV: %d wierszy, out.tout: %d probek.', n, numel(tModel));
assert(all(isfinite(raw),'all') && all(isfinite(tCsv)), ...
    'DT:InvalidLog', 'CSV zawiera niepoprawne wartosci.');
assert(max(abs(tCsv-tModel)) < 1e-8, 'DT:TimeMismatch', ...
    'Czasy w CSV i out.tout nie pokrywaja sie.');

actual = zeros(n,3);
for j = 1:3
    name = sprintf('sim_q%d',j);
    ts = out.(name);
    values = double(ts.Data(:));
    time = double(ts.Time(:));
    assert(numel(values) == n && numel(time) == n, ...
        'DT:OutputLength', '%s ma nieoczekiwana dlugosc.', name);
    assert(max(abs(time-tCsv)) < 1e-8, 'DT:OutputTime', ...
        'Czas %s nie zgadza sie z CSV.', name);
    actual(:,j) = values;
end

Ts = 0.01;
tau = 0.05;
alpha = exp(-Ts/tau);
if filterOn == 0
    expected = raw;
else
    expected = zeros(n,3);
    previous = zeros(1,3); % initial state of the Discrete Transfer Fcn
    for k = 1:n
        previous = (1-alpha)*raw(k,:) + alpha*previous;
        expected(k,:) = previous;
    end
end

errorMat = actual - expected;
metrics = struct();
metrics.filter_on = logical(filterOn);
metrics.samples = n;
metrics.alpha = alpha;
metrics.max_abs_error_rad = max(abs(errorMat),[],'all');
metrics.rmse_vs_expected_rad = sqrt(mean(errorMat.^2,'all'));
metrics.mean_step_raw_rad = mean(vecnorm(diff(raw,1,1),2,2));
metrics.mean_step_output_rad = mean(vecnorm(diff(actual,1,1),2,2));

fprintf('\n=== WERYFIKACJA FILTRA: %s ===\n', ...
    localModeName(filterOn));
fprintf('Odczyty: %d, Ts = %.3f s, tau = %.3f s\n', n, Ts, tau);
fprintf('Maksymalny blad wzgledem rownania: %.3g rad\n', ...
    metrics.max_abs_error_rad);
fprintf('RMSE wzgledem rownania: %.3g rad\n', ...
    metrics.rmse_vs_expected_rad);
fprintf('Sredni krok wejscia: %.6g rad; wyjscia: %.6g rad\n', ...
    metrics.mean_step_raw_rad, metrics.mean_step_output_rad);
assert(metrics.max_abs_error_rad < 1e-9, 'DT:FilterMismatch', ...
    'Wyjscie Simulinka nie zgadza sie z oczekiwanym filtrem.');
fprintf('PASS: sygnal wyjsciowy zgodny z trybem filtra.\n');
end

function name = localModeName(filterOn)
if filterOn == 0
    name = 'OFF';
else
    name = 'ON';
end
end
