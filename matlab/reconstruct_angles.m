function [q_out, info] = reconstruct_angles(t_sample, t_available, q_sample, t_query, method, opts)

arguments
    t_sample (:,1) double
    t_available (:,1) double
    q_sample (:,3) double
    t_query (:,1) double
    method (1,1) string {mustBeMember(method, ["ZOH", "LINEAR", "PREDICT"])}
    opts.InterpDelayS (1,1) double {mustBeNonnegative, mustBeFinite} = 0.06
    opts.MaxPredictS (1,1) double {mustBeNonnegative, mustBeFinite} = 0.10
end

n = numel(t_sample);
assert(n > 0 && numel(t_available) == n && size(q_sample,1) == n, ...
    'Time and angle arrays must contain the same positive number of samples.');
assert(all(isfinite(t_sample)) && all(isfinite(t_available)) && ...
    all(isfinite(q_sample), 'all') && all(isfinite(t_query)), ...
    'Times and angles must be finite.');
assert(all(diff(t_sample) > 0), 'Sample timestamps must increase strictly.');
assert(all(diff(t_available) >= 0), ...
    'Availability timestamps must be in nondecreasing reception order.');
assert(all(t_available >= t_sample), ...
    'For this offline common-timeline model, availability cannot precede sampling.');
assert(all(diff(t_query) >= 0), 'Query times must be nondecreasing.');

m = numel(t_query);
q_out = NaN(m, 3);
info.has_sample = false(m, 1);
info.interpolated = false(m, 1);
info.predicted = false(m, 1);
info.hold = false(m, 1);
info.newest_sample_age_s = NaN(m, 1);
info.target_time_s = t_query;
if method == "LINEAR"
    info.target_time_s = t_query - opts.InterpDelayS;
end

k = 0;
for i = 1:m
    now_s = t_query(i);
    while k < n && t_available(k+1) <= now_s
        k = k + 1;
    end
    if k == 0
        continue;
    end

    info.has_sample(i) = true;
    info.newest_sample_age_s(i) = now_s - t_sample(k);

    switch method
        case "ZOH"
            q_out(i,:) = q_sample(k,:);
            info.hold(i) = true;

        case "PREDICT"
            h = now_s - t_sample(k);
            if k >= 2 && h >= 0 && h <= opts.MaxPredictS
                slope = (q_sample(k,:) - q_sample(k-1,:)) / ...
                    (t_sample(k) - t_sample(k-1));
                q_out(i,:) = q_sample(k,:) + h * slope;
                info.predicted(i) = true;
            else
                q_out(i,:) = q_sample(k,:);
                info.hold(i) = true;
            end

        case "LINEAR"
            target = now_s - opts.InterpDelayS;
            % Search only among samples that have ALREADY arrived.
            right = find(t_sample(1:k) >= target, 1, 'first');
            if ~isempty(right) && right > 1
                left = right - 1;
                alpha = (target - t_sample(left)) / ...
                    (t_sample(right) - t_sample(left));
                q_out(i,:) = (1 - alpha) * q_sample(left,:) + ...
                    alpha * q_sample(right,:);
                info.interpolated(i) = true;
            else
                % When a bracketing pair is unavailable, fall back to ZOH.
                q_out(i,:) = q_sample(k,:);
                info.hold(i) = true;
            end
    end
end
end
