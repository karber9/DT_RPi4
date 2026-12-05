function frame = decode_state_frame(payload)

    if ~isa(payload, 'uint8') || ~isvector(payload)
        error('DT:Type', 'Dane muszą być wektorem uint8.');
    end

    if numel(payload) ~= 57
        error('DT:Length', 'Ramka musi mieć dokładnie 57 bajtów.');
    end

    payload = reshape(payload, 1, []);
    frame.version = payload(1);

    if frame.version ~= 1
        error('DT:Version', 'Nieobsługiwana wersja ramki.');
    end

    frame.run_id      = read_le(payload(2:9),   'uint64');
    frame.seq         = read_le(payload(10:17), 'uint64');
    frame.t_sample_ns = read_le(payload(18:25), 'uint64');
    frame.t_send_ns   = read_le(payload(26:33), 'uint64');
    frame.angles      = read_le(payload(34:57), 'double');

    if frame.run_id == 0
        error('DT:RunId', 'run_id musi być większe od zera.');
    end

    if any(~isfinite(frame.angles))
        error('DT:Angles', 'Kąty nie mogą zawierać NaN ani Inf.');
    end
end


function values = read_le(bytes, target_type)
%little endian

    values = typecast(bytes, target_type);

    [~, ~, endian] = computer;
    if endian == 'B'
        values = swapbytes(values);
    end
end