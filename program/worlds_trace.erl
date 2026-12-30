%% Sends each line of main.lfe that runs as @line_started, and each variable
%% it binds as @variable_changed, on the calls pipe in INTEROP_CALLS.
%%
%% bin/build-program.sh calls build/0 in the folder of the program's copied
%% code. It compiles every module as written, then compiles main.lfe again
%% through worlds_lfe, which adds the calls to line/1 and var/3.
%% bin/run-program.sh calls main/0, which opens the pipe and runs main:main/0.
-module(worlds_trace).
-export([build/0, plain/0, traced/0]).
-export([main/0, run/1, connect/0, line/1, var/3, send/1]).

-define(LINE_LIMIT, 10000).

%% ---------------------------------------------------------------------
%% Building

build() ->
    case plain() of
        ok ->
            traced(),
            erlang:halt(0);
        error ->
            erlang:halt(1)
    end.

%% Compiles every module as written, so the compiler's errors and warnings
%% describe the student's code. It goes on after one fails, so that every
%% error is shown.
plain() ->
    Results = [lfe_comp:file(File, [report, {outdir, "../ebin"}])
               || File <- lists:sort(filelib:wildcard("*.lfe"))],
    case lists:all(fun(Result) -> is_tuple(Result) andalso element(1, Result) =:= ok end, Results) of
        true -> ok;
        false -> error
    end.

%% If the traced compile fails, the plain build stays, and
%% bin/run-program.sh leaves programs.executed_lines out of @launched.
%% With type optimisation, the compiler turns a call it can prove will fail
%% into a tail call, so the callers' frames vanish from a crash's stack.
traced() ->
    case worlds_lfe:compile("main.lfe", [no_type_opt]) of
        {ok, Binary} -> ok = file:write_file("../ebin/main.beam", Binary);
        error -> ok = file:write_file("../worlds/untraced", <<>>)
    end.

%% ---------------------------------------------------------------------
%% Running

main() ->
    run(fun main:main/0).

run(Program) ->
    start(),
    Program().

%% Opens the calls pipe once, as an ordinary file, which any process can
%% write to. Each write waits until the text is written, so the events stay in
%% order with the interop layer's calls. The interop layer connects first, so
%% program_started comes before the first line.
start() ->
    case os:getenv("INTEROP_CALLS") of
        Path when Path =:= false; Path =:= "" ->
            ok;
        Path ->
            {ok, Pipe} = file:open(Path, [append, binary]),
            persistent_term:put({?MODULE, pipe}, Pipe),
            persistent_term:put({?MODULE, lines}, counters:new(1, [atomics])),
            connect()
    end.

connect() ->
    _ = code:ensure_loaded(interop),
    case erlang:function_exported(interop, connect, 0) of
        true -> interop:connect();
        false -> ok
    end.

%% The process keeps the line, for a print that the walk couldn't tag.
line(Line) ->
    case persistent_term:get({?MODULE, lines}, undefined) of
        undefined ->
            ok;
        Lines ->
            counters:add(Lines, 1, 1),
            case counters:get(Lines, 1) of
                N when N =< ?LINE_LIMIT -> put({?MODULE, line}, Line), send(["line_started", Line]);
                N when N =:= ?LINE_LIMIT + 1 -> send(["lines_stopped", Line]);
                _ -> ok
            end
    end.

%% A value is written as LFE writes it, on one line, 20 levels deep at most.
var(Line, Name, Value) ->
    case persistent_term:get({?MODULE, lines}, undefined) of
        undefined ->
            ok;
        Lines ->
            case counters:get(Lines, 1) =< ?LINE_LIMIT of
                true -> send(["variable_changed", Line, Name, lfe_io:prettyprint1(Value, 20, 0, 1000000)]);
                false -> ok
            end
    end.

send(Fields) ->
    case persistent_term:get({?MODULE, pipe}, undefined) of
        undefined -> ok;
        Pipe -> ok = file:write(Pipe, ["@", lists:join("\t", [escape(Field) || Field <- Fields]), "\n"])
    end.

escape(Field) when is_integer(Field) -> integer_to_binary(Field);
escape(Field) when is_atom(Field) -> atom_to_binary(Field);
escape(Field) ->
    lists:foldl(fun({From, To}, Text) -> binary:replace(Text, From, To, [global]) end,
                unicode:characters_to_binary(Field),
                [{<<"\\">>, <<"\\\\">>}, {<<"\t">>, <<"\\t">>}, {<<"\n">>, <<"\\n">>}, {<<"\r">>, <<"\\r">>}]).
