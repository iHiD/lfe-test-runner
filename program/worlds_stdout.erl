%% Sends each print of a student's program on the calls pipe in INTEROP_CALLS,
%% as @stdout_written with the line of main.lfe that printed it.
%%
%% Every print on the BEAM is a message to the printing process's group
%% leader, which replies once the text is written. run/1 puts a group leader in
%% front of the program that sends each print on the pipe before it replies, so
%% prints reach the pipe in order with the program's calls.
%%
%% The group leader can't learn the line from the stack, because a print in
%% the last position of a function leaves no frame for that function, and
%% LFE's frames only have their defun's line. So worlds_lfe turns each print in
%% main.lfe into print_at/4 with its line, and print_at/4 keeps the line in the
%% process dictionary while the print runs.
-module(worlds_stdout).
-export([main/0, run/1, print_at/4]).

%% ---------------------------------------------------------------------
%% The call the walk adds

print_at(Line, Module, Function, Args) ->
    Outer = put({?MODULE, line}, Line),
    try
        apply(Module, Function, Args)
    catch
        %% The error names the program's own call, as it would without the rewrite.
        Class:Reason:Stack ->
            erlang:raise(Class, Reason, [Frame || Frame <- Stack, element(1, Frame) =/= ?MODULE])
    after
        case Outer of
            undefined -> erase({?MODULE, line});
            _ -> put({?MODULE, line}, Outer)
        end
    end.

%% ---------------------------------------------------------------------
%% Running

main() ->
    run(fun worlds_trace:main/0).

%% Runs the program with the group leader, which the processes it spawns
%% inherit. worlds_trace connects the interop layer first, so program_started
%% comes before the first print.
run(Program) ->
    case os:getenv("INTEROP_CALLS") of
        Path when Path =:= false; Path =:= "" ->
            Program();
        Path ->
            Original = group_leader(),
            Self = self(),
            Leader = spawn_link(fun() -> leader(open(Path, Self), Original) end),
            receive
                {Leader, opened} -> ok
            end,
            group_leader(Leader, self()),
            try
                Program()
            after
                group_leader(Original, self())
            end
    end.

open(Path, Parent) ->
    {ok, Pipe} = file:open(Path, [append, raw, binary]),
    Parent ! {self(), opened},
    Pipe.

%% ---------------------------------------------------------------------
%% The group leader

%% A request that isn't a print, such as reading input, goes to the original
%% group leader, which replies straight to the program.
leader(Pipe, Original) ->
    receive
        {io_request, From, ReplyAs, Request} = Message ->
            case text(Request) of
                {ok, <<>>} ->
                    From ! {io_reply, ReplyAs, ok};
                {ok, Text} ->
                    ok = file:write(Pipe, ["@stdout_written\t", line(From), "\t", escape(Text), "\n"]),
                    From ! {io_reply, ReplyAs, ok};
                {error, _} = Error ->
                    From ! {io_reply, ReplyAs, Error};
                forward ->
                    Original ! Message
            end;
        _ ->
            ok
    end,
    leader(Pipe, Original).

text({put_chars, Encoding, Chars}) ->
    binary(Encoding, Chars);
text({put_chars, Encoding, Module, Function, Args}) ->
    try apply(Module, Function, Args) of
        Chars -> binary(Encoding, Chars)
    catch
        _:_ -> {error, Function}
    end;
text({put_chars, Chars}) ->
    binary(latin1, Chars);
text({put_chars, Module, Function, Args}) ->
    text({put_chars, latin1, Module, Function, Args});
text({requests, Requests}) ->
    Texts = [text(Request) || Request <- Requests],
    case lists:all(fun({ok, _}) -> true; (_) -> false end, Texts) of
        true -> {ok, << <<Text/binary>> || {ok, Text} <- Texts >>};
        false -> forward
    end;
text(_) ->
    forward.

binary(Encoding, Chars) ->
    case unicode:characters_to_binary(Chars, Encoding) of
        Binary when is_binary(Binary) -> {ok, Binary};
        _ -> {error, put_chars}
    end.

%% The printing process waits for the reply, so its dictionary still holds
%% the line set by print_at/4. A print the walk didn't tag, such as one inside
%% a macro, takes the last line that started, and failing that has no line.
line(Pid) ->
    case erlang:process_info(Pid, dictionary) of
        {dictionary, Dictionary} ->
            case lists:keyfind({?MODULE, line}, 1, Dictionary) of
                {_, Line} -> integer_to_binary(Line);
                false ->
                    case lists:keyfind({worlds_trace, line}, 1, Dictionary) of
                        {_, Line} -> integer_to_binary(Line);
                        false -> <<>>
                    end
            end;
        _ ->
            <<>>
    end.

escape(Text) ->
    lists:foldl(fun({From, To}, Acc) -> binary:replace(Acc, From, To, [global]) end, Text,
                [{<<"\\">>, <<"\\\\">>}, {<<"\t">>, <<"\\t">>}, {<<"\n">>, <<"\\n">>}, {<<"\r">>, <<"\\r">>}]).
