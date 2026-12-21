-module(buenzli_proc_ffi).
-export([run_command/5, monotonic_ms/0]).

monotonic_ms() ->
    erlang:monotonic_time(millisecond).

run_command(Executable, Args, Cwd, TimeoutMs, MaxBytes) ->
    ExeStr = unicode:characters_to_list(Executable),
    case os:find_executable(ExeStr) of
        false ->
            {error, <<"Executable not found: ", Executable/binary>>};
        ResolvedExe ->
            ArgStrs = [unicode:characters_to_list(A) || A <- Args],
            BaseOpts = [
                {args, ArgStrs},
                binary,
                exit_status,
                stderr_to_stdout,
                hide
            ],
            Opts = case Cwd of
                <<>> -> BaseOpts;
                _ -> [{cd, unicode:characters_to_list(Cwd)} | BaseOpts]
            end,
            try
                Port = open_port({spawn_executable, ResolvedExe}, Opts),
                Deadline = erlang:monotonic_time(millisecond) + max(TimeoutMs, 1),
                collect(Port, Deadline, max(MaxBytes, 1), 0, [])
            catch
                error:Reason ->
                    Msg = iolist_to_binary(io_lib:format("Failed to spawn ~s: ~p", [ExeStr, Reason])),
                    {error, Msg}
            end
    end.

collect(Port, Deadline, MaxBytes, Used, Acc) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining =< 0 of
        true ->
            safe_close(Port),
            {error, <<"Command timed out">>};
        false ->
            receive
                {Port, {data, Chunk}} ->
                    Size = byte_size(Chunk),
                    case Used + Size > MaxBytes of
                        true ->
                            safe_close(Port),
                            {error, <<"Command output exceeded byte limit">>};
                        false ->
                            collect(Port, Deadline, MaxBytes, Used + Size, [Chunk | Acc])
                    end;
                {Port, {exit_status, Code}} ->
                    Output = iolist_to_binary(lists:reverse(Acc)),
                    {ok, {Code, Output}}
            after Remaining ->
                safe_close(Port),
                {error, <<"Command timed out">>}
            end
    end.

safe_close(Port) ->
    case erlang:port_info(Port) of
        undefined -> ok;
        _ ->
            catch port_close(Port),
            flush_port(Port)
    end.

flush_port(Port) ->
    receive
        {Port, _} -> flush_port(Port)
    after 0 ->
        ok
    end.
