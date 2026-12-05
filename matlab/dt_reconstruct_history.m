function [q, info] = dt_reconstruct_history(h, mode, queryRelS, interpDelayS, maxPredictS)

if nargin < 4 || isempty(interpDelayS), interpDelayS = 0.06; end
if nargin < 5 || isempty(maxPredictS), maxPredictS = 0.10; end
validateattributes(mode, {'double'}, ...
    {'scalar','real','finite','integer','>=',0,'<=',2});
validateattributes(queryRelS, {'double'}, {'scalar','real','finite'});
validateattributes(interpDelayS, {'double'}, ...
    {'scalar','real','finite','nonnegative'});
validateattributes(maxPredictS, {'double'}, ...
    {'scalar','real','finite','nonnegative'});
assert(isstruct(h) && isfield(h,'count') && isfield(h,'q_rad') && ...
    isfield(h,'t_sample_rel_s'), 'DT:HistoryFormat', ...
    'Niepoprawny format historii.');
n = double(h.count);
assert(n >= 1 && n == floor(n) && n <= size(h.q_rad,2) && ...
    n <= numel(h.t_sample_rel_s) && size(h.q_rad,1) == 3, ...
    'DT:HistorySize','Niepoprawna liczba probek.');
qMat = double(h.q_rad(:,1:n));
t = double(h.t_sample_rel_s(1:n));
assert(all(isfinite(qMat),'all') && all(isfinite(t)), ...
    'DT:HistoryFinite','Historia zawiera NaN/Inf.');

names = {'ZOH','LINEAR','PREDICT'};
requested = names{mode+1};
q = qMat(:,end);  % safe fallback, existing behavior
info = struct('requested_method',requested, ...
    'used_method','ZOH', 'reason','hold', ...
    'interpolated',false, 'predicted',false, 'hold',true, ...
    'query_rel_s',queryRelS, ...
    'target_rel_s',queryRelS, ...
    'source_used_rel_s',t(end));
if mode == 1
    info.target_rel_s = queryRelS - interpDelayS;
end
if mode == 0
    info.reason = 'zoh';
    return;
end
if n < 2
    info.reason = 'insufficient_history';
    return;
end
if any(diff(t) <= 0)
    info.reason = 'nonmonotonic_sample_time';
    return;
end

switch mode
    case 1  % interpolation only inside two already received samples
        target = info.target_rel_s;
        right = find(t >= target, 1, 'first');
        if isempty(right) || right == 1 || target < t(1)
            info.reason = 'no_bracketing_samples';
            return;
        end
        left = right - 1;
        alpha = (target - t(left)) / (t(right) - t(left));
        if alpha < 0 || alpha > 1
            info.reason = 'no_bracketing_samples';
            return;
        end
        q = (1-alpha)*qMat(:,left) + alpha*qMat(:,right);
        info.used_method = 'LINEAR';
        info.reason = 'interpolated';
        info.source_used_rel_s = target;
        info.interpolated = true;
        info.hold = false;

    case 2  % extrapolate only after newest source sample, bounded horizon
        horizon = queryRelS - t(end);
        if horizon < 0
            info.reason = 'source_time_ahead_of_local_anchor';
            return;
        end
        if horizon > maxPredictS
            info.reason = 'prediction_horizon_exceeded';
            return;
        end
        slope = (qMat(:,end) - qMat(:,end-1)) / (t(end)-t(end-1));
        q = qMat(:,end) + horizon*slope;
        info.used_method = 'PREDICT';
        info.reason = 'predicted';
        info.source_used_rel_s = queryRelS;
        info.predicted = true;
        info.hold = false;
end
end
