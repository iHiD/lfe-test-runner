%% Sends the errors of a student's program on the calls pipe in INTEROP_CALLS,
%% as @error_raised and @error_frame_added.
%%
%% bin/build-program.sh calls build/0, which builds the program as
%% worlds_trace:build/0 does and sends any errors in main.lfe.
%% bin/run-program.sh calls main/0, which runs the program through
%% worlds_stdout:main/0 and sends the error if the program crashes.
-module(worlds_errors).
-export([build/0, compile_errors/0, main/0, run/1]).

%% ---------------------------------------------------------------------
%% Building

build() ->
    case worlds_trace:plain() of
        ok ->
            worlds_trace:traced(),
            erlang:halt(0);
        error ->
            compile_errors(),
            erlang:halt(1)
    end.

%% The plain build has already printed the errors, so this compiles main.lfe
%% again to get them as data. If the failure was in another module, main.lfe
%% may compile, and then there is nothing to send.
compile_errors() ->
    case lfe_comp:file("main.lfe", [return, binary]) of
        {error, ModuleErrors, Errors, _Warnings} ->
            Infos = [Info || {error, Files, _} <- ModuleErrors, Info <- main_infos(Files)]
                ++ main_infos(Errors),
            Tokens = tokens(),
            [compile_error(Info, Tokens) || Info <- first_syntax_error(lists:usort(Infos))];
        _ ->
            ok
    end.

main_infos(Files) ->
    [Info || {File, Infos} <- Files, filename:basename(File) =:= "main.lfe", Info <- Infos].

%% After a syntax error, LFE reports nothing else in the file. The lint can
%% report the same error twice, so the list has no repeats.
first_syntax_error(Infos) ->
    case [Info || {_, Module, _} = Info <- Infos, kind(Module) =:= "syntax"] of
        [First | _] -> [First];
        [] -> Infos
    end.

compile_error({FormLine, Module, Description}, Tokens) ->
    Line = line(FormLine, Description, Tokens),
    Message = unicode:characters_to_binary(Module:format_error(Description)),
    Raw = ["main.lfe:", integer_to_list(Line), ": ", Message],
    send(["error_raised", kind(Module), Line, compile_type(Module, Description), Message,
                       "file", "main.lfe", "raw", Raw]).

kind(lfe_scan) -> "syntax";
kind(lfe_parse) -> "syntax";
kind(lfe_io) -> "syntax";
kind(_) -> "compile".

%% A syntax error has no name of its own. Other errors are tagged, such as
%% unbound_symbol in {unbound_symbol, y}.
compile_type(Module, Description) ->
    case kind(Module) of
        "syntax" -> "";
        _ when is_atom(Description) -> Description;
        _ when is_tuple(Description), is_atom(element(1, Description)) -> element(1, Description);
        _ -> Module
    end.

%% LFE gives the line of the top-level form. If the error names a symbol,
%% the first line of that form with the symbol is closer.
line(FormLine, Description, Tokens) ->
    Symbol = case Description of
                 {undefined_function, {Function, _}} -> Function;
                 {unbound_symbol, S} -> S;
                 {unbound_symb, S} -> S;
                 {undefined_symbol, S} -> S;
                 _ -> none
             end,
    Next = case [L || L <- form_lines(Tokens), L > FormLine] of
               [] -> infinity;
               Lines -> lists:min(Lines)
           end,
    case [L || {symbol, L, S} <- Tokens, S =:= Symbol, L >= FormLine, L < Next] of
        [L | _] when Symbol =/= none -> L;
        _ -> FormLine
    end.

tokens() ->
    {ok, Text} = file:read_file("main.lfe"),
    case lfe_scan:string(unicode:characters_to_list(Text)) of
        {ok, Tokens, _} -> Tokens;
        _ -> []
    end.

%% The lines that top-level forms start on.
form_lines(Tokens) -> form_lines(Tokens, 0, []).

form_lines([], _Depth, Lines) -> lists:reverse(Lines);
form_lines([{Open, L} | Rest], 0, Lines) when Open =:= '('; Open =:= '[' -> form_lines(Rest, 1, [L | Lines]);
form_lines([{Open, _} | Rest], Depth, Lines) when Open =:= '('; Open =:= '['; Open =:= '#(';
                                                  Open =:= '#B('; Open =:= '#M(' ->
    form_lines(Rest, Depth + 1, Lines);
form_lines([{Close, _} | Rest], Depth, Lines) when Close =:= ')'; Close =:= ']' -> form_lines(Rest, max(Depth - 1, 0), Lines);
form_lines([_ | Rest], Depth, Lines) -> form_lines(Rest, Depth, Lines).

%% ---------------------------------------------------------------------
%% Running

main() ->
    run(fun worlds_stdout:main/0).

%% Runs the program. If it crashes, this sends the error, prints LFE's own
%% description of it on the error output, and stops with exit code 1.
run(Program) ->
    %% The BEAM keeps 8 frames of a stack by default.
    erlang:system_flag(backtrace_depth, 64),
    try
        Program()
    catch
        exit:normal ->
            ok;
        Class:Reason:Stack ->
            runtime_error(Class, Reason, Stack),
            erlang:halt(1)
    end.

%% The stack has a frame for each call that was still running in main.lfe,
%% innermost first. A call in the last position of a function leaves no frame.
runtime_error(Class, Reason, FullStack) ->
    Stack = lists:takewhile(fun(Frame) -> not runner(element(1, Frame)) end, FullStack),
    Raw = string:trim(unicode:characters_to_binary(
                        lfe_error:format_exception(Class, Reason, Stack, fun(_, _, _) -> false end,
                                                   fun(Term, Indent) -> lfe_io:prettyprint1(Term, 15, Indent, 80) end, 1)),
                      trailing),
    io:put_chars(standard_error, [Raw, "\n"]),
    Frames = [{Line, function(Function, Arity)}
              || {main, Function, Arity, Location} <- Stack,
                 Line <- [proplists:get_value(line, Location)], is_integer(Line)],
    Line = case Frames of
               [{First, _} | _] -> First;
               [] -> ""
           end,
    send(["error_raised", "runtime", Line, runtime_type(Class, Reason), message(Raw),
                       "file", "main.lfe", "raw", Raw]),
    [send(["error_frame_added", FrameLine, "main.lfe", Name]) || {FrameLine, Name} <- Frames],
    ok.

%% The stack below the program's frames is the runner's own modules, then Erlang's start.
runner(Module) -> lists:prefix("worlds_", atom_to_list(Module)).

%% badmatch in {badmatch, 3}, badarith, or the class of a throw or an exit.
runtime_type(error, Reason) when is_atom(Reason) -> Reason;
runtime_type(error, Reason) when is_tuple(Reason), is_atom(element(1, Reason)) -> element(1, Reason);
runtime_type(Class, _) -> Class.

%% The first line of LFE's description, such as "error in arithmetic
%% expression", without "exception error: " in front.
message(Raw) ->
    [First | _] = binary:split(Raw, <<"\n">>),
    case re:run(First, <<"^exception [a-z]+: (.*)$">>, [{capture, all_but_first, binary}, unicode]) of
        {match, [Message]} -> Message;
        nomatch -> First
    end.

function(Function, Arity) when is_list(Arity) -> function(Function, length(Arity));
function(Function, Arity) -> io_lib:format("main:~ts/~b", [Function, Arity]).

%% ---------------------------------------------------------------------
%% The calls pipe

%% The build has no pipe open, and a crash can come before the program opens
%% one, so each event opens the pipe for itself.
send(Fields) ->
    case os:getenv("INTEROP_CALLS") of
        Path when Path =:= false; Path =:= "" ->
            ok;
        Path ->
            {ok, Pipe} = file:open(Path, [append, raw, binary]),
            ok = file:write(Pipe, ["@", lists:join("\t", [escape(Field) || Field <- Fields]), "\n"]),
            ok = file:close(Pipe)
    end.

escape(Field) when is_integer(Field) -> integer_to_binary(Field);
escape(Field) when is_atom(Field) -> atom_to_binary(Field);
escape(Field) ->
    lists:foldl(fun({From, To}, Text) -> binary:replace(Text, From, To, [global]) end,
                unicode:characters_to_binary(Field),
                [{<<"\\">>, <<"\\\\">>}, {<<"\t">>, <<"\\t">>}, {<<"\n">>, <<"\\n">>}, {<<"\r">>, <<"\\r">>}]).
