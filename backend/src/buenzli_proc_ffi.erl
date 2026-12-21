-module(buenzli_proc_ffi).
-export([run_command/5, run_command_stdout/5, run_command_prefix/5, monotonic_ms/0, halt_code/1]).

halt_code(Code) ->
    init:stop(Code),
    receive
        after infinity -> ok
    end.

monotonic_ms() ->
    erlang:monotonic_time(millisecond).

run_command(Executable, Args, Cwd, TimeoutMs, MaxBytes) ->
    run_command_opts(Executable, Args, Cwd, TimeoutMs, MaxBytes, true, strict).

run_command_stdout(Executable, Args, Cwd, TimeoutMs, MaxBytes) ->
    run_command_opts(Executable, Args, Cwd, TimeoutMs, MaxBytes, false, strict).

run_command_prefix(Executable, Args, Cwd, TimeoutMs, MaxBytes) ->
    run_command_opts(Executable, Args, Cwd, TimeoutMs, MaxBytes, true, truncate).

run_command_opts(Executable, Args, Cwd, TimeoutMs, MaxBytes, MergeStderr, LimitMode) ->
    ExeStr = unicode:characters_to_list(Executable),
    case os:find_executable(ExeStr) of
        false ->
            {error, <<"Executable not found: ", Executable/binary>>};
        ResolvedExe ->
            BaseOpts0 = [
                {args, Args},
                binary,
                exit_status,
                hide
            ],
            BaseOpts = case MergeStderr of
                true -> [stderr_to_stdout | BaseOpts0];
                false -> BaseOpts0
            end,
            Opts = case Cwd of
                <<>> -> BaseOpts;
                _ -> [{cd, Cwd} | BaseOpts]
            end,
            try
                Port = open_port({spawn_executable, ResolvedExe}, Opts),
                OsPid = case erlang:port_info(Port, os_pid) of
                    {os_pid, P} -> P;
                    _ -> undefined
                end,
                Watchdog = start_watchdog(self(), OsPid),
                Deadline = erlang:monotonic_time(millisecond) + max(TimeoutMs, 1),
                Result = collect(Port, OsPid, Deadline, max(MaxBytes, 1), LimitMode, 0, []),
                stop_watchdog(Watchdog),
                Result
            catch
                error:Reason ->
                    Msg = unicode:characters_to_binary(
                        io_lib:format("Failed to spawn ~ts: ~p", [Executable, Reason])
                    ),
                    {error, Msg}
            end
    end.

collect(Port, OsPid, Deadline, MaxBytes, LimitMode, Used, Acc) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining =< 0 of
        true ->
            terminate_port(Port, OsPid),
            {error, <<"Command timed out">>};
        false ->
            receive
                {Port, {data, Chunk}} ->
                    Size = byte_size(Chunk),
                    case Used + Size > MaxBytes of
                        true ->
                            case LimitMode of
                                truncate ->
                                    Take = max(MaxBytes - Used, 0),
                                    Prefix = binary:part(Chunk, 0, Take),
                                    terminate_port(Port, OsPid),
                                    Raw = iolist_to_binary(lists:reverse([Prefix | Acc])),
                                    {ok, {0, sanitize_utf8(Raw)}};
                                strict ->
                                    terminate_port(Port, OsPid),
                                    {error, <<"Command output exceeded byte limit">>}
                            end;
                        false ->
                            collect(Port, OsPid, Deadline, MaxBytes, LimitMode, Used + Size, [Chunk | Acc])
                    end;
                {Port, {exit_status, Code}} ->
                    Raw = iolist_to_binary(lists:reverse(Acc)),
                    {ok, {Code, sanitize_utf8(Raw)}}
            after Remaining ->
                terminate_port(Port, OsPid),
                {error, <<"Command timed out">>}
            end
    end.

terminate_port(Port, OsPid) ->
    case erlang:port_info(Port) of
        undefined -> ok;
        _ ->
            catch port_close(Port),
            flush_port(Port)
    end,
    kill_os_pid(OsPid).

start_watchdog(_Owner, undefined) ->
    undefined;
start_watchdog(Owner, OsPid) ->
    spawn(fun() ->
        Ref = monitor(process, Owner),
        receive
            {stop, Owner} ->
                demonitor(Ref, [flush]);
            {'DOWN', Ref, process, Owner, _Reason} ->
                kill_os_pid(OsPid)
        end
    end).

stop_watchdog(undefined) ->
    ok;
stop_watchdog(Pid) ->
    Pid ! {stop, self()},
    ok.

kill_os_pid(undefined) ->
    ok;
kill_os_pid(OsPid) when is_integer(OsPid), OsPid > 0 ->
    PidBin = integer_to_binary(OsPid),
    case os:type() of
        {win32, _} ->
            spawn_kill("taskkill", [<<"/T">>, <<"/F">>, <<"/PID">>, PidBin]);
        {unix, _} ->
            spawn_kill("kill", [<<"-9">>, PidBin]);
        _ ->
            ok
    end;
kill_os_pid(_) ->
    ok.

spawn_kill(Cmd, Args) ->
    case os:find_executable(Cmd) of
        false -> ok;
        Exe ->
            try
                P = open_port(
                    {spawn_executable, Exe},
                    [{args, Args}, binary, exit_status, stderr_to_stdout, hide]
                ),
                receive
                    {P, {exit_status, _}} ->
                        flush_port(P),
                        ok
                after 1000 ->
                    catch port_close(P),
                    flush_port(P),
                    ok
                end
            catch
                _:_ -> ok
            end
    end.

flush_port(Port) ->
    receive
        {Port, _} -> flush_port(Port)
    after 0 ->
        ok
    end.

sanitize_utf8(Bin) ->
    sanitize_utf8_loop(Bin, []).

sanitize_utf8_loop(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
sanitize_utf8_loop(Bin, Acc) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid) ->
            iolist_to_binary(lists:reverse([Valid | Acc]));
        {error, Good, <<_, Rest/binary>>} ->
            sanitize_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>>, Good | Acc]);
        {incomplete, Good, _Rest} ->
            iolist_to_binary(lists:reverse([<<16#EF, 16#BF, 16#BD>>, Good | Acc]))
    end.
