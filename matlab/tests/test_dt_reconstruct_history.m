function test_dt_reconstruct_history()

h = struct();
h.count = 3;
h.q_rad = [0,1,2,nan,nan; 0,0,0,nan,nan; 0,0,0,nan,nan];
h.t_sample_rel_s = [-0.10,-0.05,0,nan,nan];

[q,i] = dt_reconstruct_history(h,0,0.01);
assert(norm(q-[2;0;0]) < 1e-12 && i.hold);
[q,i] = dt_reconstruct_history(h,1,0.01);
assert(norm(q-[1;0;0]) < 1e-10 && i.interpolated);
[q,i] = dt_reconstruct_history(h,2,0.01);
assert(norm(q-[2.2;0;0]) < 1e-10 && i.predicted);
[q,i] = dt_reconstruct_history(h,2,0.12);
assert(norm(q-[2;0;0]) < 1e-12 && i.hold && ...
    strcmp(i.reason,'prediction_horizon_exceeded'));
[q,i] = dt_reconstruct_history(h,1,0.09);
assert(norm(q-[2;0;0]) < 1e-12 && i.hold);

h.count = 1;
h.t_sample_rel_s(1) = 0;
[q,i] = dt_reconstruct_history(h,2,0.01);
assert(norm(q-[0;0;0]) < 1e-12 && i.hold);

% Advancing sample history MUST NOT move the reconstruction clock origin.
h.count = 3;
h.q_rad(1,1:3) = [1,2,3];
h.t_sample_rel_s(1:3) = [-0.05,0,0.05];
[q,i] = dt_reconstruct_history(h,2,0.06);
assert(norm(q-[3.2;0;0]) < 1e-10 && i.predicted);
[q,i] = dt_reconstruct_history(h,1,0.06);
assert(norm(q-[2;0;0]) < 1e-10 && i.interpolated);

% Missing/irregular samples may be interpolated across a wider gap.
h.q_rad(1,1:3) = [0,1,3];
h.t_sample_rel_s(1:3) = [0,0.05,0.15];
[q,i] = dt_reconstruct_history(h,1,0.16,0.06);
assert(norm(q-[2;0;0]) < 1e-10 && i.interpolated);

% No usable future samples: fallback, not look-ahead.
[q,i] = dt_reconstruct_history(h,1,0.31,0.06);
assert(norm(q-[3;0;0]) < 1e-10 && i.hold);

% Invalid Pi time order: no extrapolation on invalid timestamps.
h.t_sample_rel_s(1:3) = [0,0.05,0.04];
[q,i] = dt_reconstruct_history(h,2,0.06);
assert(norm(q-[3;0;0]) < 1e-10 && i.hold && ...
    strcmp(i.reason,'nonmonotonic_sample_time'));

fprintf('OK: 11 testow rekonstrukcji ze stala osia czasu.\n');
end
