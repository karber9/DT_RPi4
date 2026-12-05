function test_log_experiment_run()

root = tempname;
sessions = fullfile(root,'results','simulink_receiver_sessions');
mkdir(sessions);
guard = onCleanup(@() rmdir(root,'s'));

% 0 = OFF, 1 = ON. Both sessions must be appended to one aggregate.
for filterOn = 0:1
    if filterOn == 0
        sessionId = repmat('1',1,32);
    else
        sessionId = repmat('2',1,32);
    end
    sessionDir = fullfile(sessions,sessionId);
    mkdir(sessionDir);
    n = 6;
    t = (0:n-1)'*0.01;
    x = [zeros(2,3); repmat([0.4,-0.3,0.1],4,1)];
    T = table((1:n)',t,repmat(0,n,1), ...
        repmat("ZOH",n,1),repmat("ZOH",n,1),repmat("zoh",n,1), ...
        ones(n,1),zeros(n,1), ...
        repmat(0.01,n,1),repmat(0.0008,n,1), ...
        x(:,1),x(:,2),x(:,3), ...
        'VariableNames',{'read_index','t_sim_s','mode', ...
        'requested_method','used_method','reason','has_sample','stale', ...
        'rx_to_read_s','reconstruction_compute_s', ...
        'q1_out','q2_out','q3_out'});
    writetable(T,fullfile(sessionDir,'reconstruction_updates.csv'));
    receiverRows = table(["selected";"selected"], ...
        ["123456789012345678";"123456789062345678"], ...
        'VariableNames',{'selection','t_recv_mono_ns'});
    writetable(receiverRows,fullfile(sessionDir,'receiver.csv'));
    summary = struct();
    summary.reception_log_complete = true;
    summary.receiver = struct('received',2,'selected',2, ...
        'duplicates',0,'out_of_order',0);
    summary.model_log = struct('rows_written',n,'distinct_samples_read',2);
    putJson(fullfile(sessionDir,'receiver_summary.json'),summary);
    clock = struct('anchor_run_id','18446744073709551612', ...
        'interp_delay_s',0.10,'max_predict_s',0.10);
    putJson(fullfile(sessionDir,'reconstruction_clock.json'),clock);

    alpha = exp(-0.01/0.05);
    y = zeros(n,3);
    if filterOn == 0
        y = x;
    else
        prev = zeros(1,3);
        for k=1:n
            prev = (1-alpha)*x(k,:) + alpha*prev;
            y(k,:) = prev;
        end
    end
    out = struct();
    out.tout = t;
    for j=1:3
        out.(sprintf('sim_q%d',j)) = struct( ...
            'Data',y(:,j),'Time',t);
    end

    record = log_experiment_run(out,sessionDir,filterOn,"PILOT_TEST");
    assert(record.filter_on == filterOn && record.model_reads == n);
    assert(record.model_reads_fresh == n);
    assert(record.method_used_pct_fresh == 100);
    assert(record.rx_interarrival_mean_ms > 49.99 && ...
        record.rx_interarrival_mean_ms < 50.01);
    assert(isnan(record.rmse_current_reference_rad));
    assert(isnan(record.e2e_motion_latency_ms));

    % An identical session MUST NOT silently appear a second time.
    gotDuplicate = false;
    try
        log_experiment_run(out,sessionDir,filterOn,"PILOT_TEST");
    catch err
        gotDuplicate = strcmp(err.identifier,'DT:SessionAlreadyLogged');
    end
    assert(gotDuplicate,'Duplicate session protection did not work.');
end

summaryCsv = fullfile(root,'results','experiment_summary.csv');
assert(isfile(summaryCsv));
A = readtable(summaryCsv,'TextType','string');
assert(height(A)==2 && all(sort(A.filter_on)==[0;1]));
assert(all(A.model_reads == 6));

fprintf('OK: experiment_summary.csv, OFF/ON, metryki i blokada duplikatow.\n');
clear guard
end

function putJson(path, value)
[fid,msg] = fopen(path,'w');
assert(fid ~= -1,'%s',msg);
cleanup = onCleanup(@() fclose(fid));
fprintf(fid,'%s\n',jsonencode(value));
clear cleanup
end
