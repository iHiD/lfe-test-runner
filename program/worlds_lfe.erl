%% Builds a traced copy of main.lfe, which sends each line that runs.
%%
%% LFE's compiler gives every expression in a function the line of its
%% `defun`, so the line of each expression has to come from the tokens.
%% read/1 wraps every form that starts a line of main.lfe as
%% (worlds-at N ...), on the same line, so the line travels with the code
%% through LFE's parser and macros. walk/1 knows LFE's special forms. It turns
%% each wrapper in an expression into (progn (worlds_trace:line N) ...), adds
%% worlds_trace:var calls for the variables that patterns bind, and strips the
%% wrappers from patterns, guards, quoted data and every form it doesn't know.
%% It also turns each print into worlds_stdout:print_at/4 with its line.
%% parse_transform/2 then gives every node of the generated Erlang code the
%% line of the line call before it, so stack frames show the student's lines.
-module(worlds_lfe).
-export([compile/2, read/1, walk/1, parse_transform/2]).

-define(AT, 'worlds-at').

%% Forms whose arguments may not be code. A wrapper inside them is stripped,
%% so their lines show only through the line of the form that holds them.
-define(OPAQUE, [backquote, binary, lc, 'list-comp', bc, 'binary-comp', 'maybe',
                 '->', '->>', doto, 'match-spec', 'ets-ms', qlc, 'when',
                 defmacro, defsyntax, defrecord, defstruct, defmodule,
                 'include-lib', 'include-file', 'eval-when-compile']).

%% ---------------------------------------------------------------------
%% Compiling

%% Returns {ok, Binary} with the traced module, or error. Options go to
%% lfe_comp:forms/2, and so to Erlang's compiler.
compile(File, Options) ->
    try read(File) of
        {ok, Forms, _Tokens} ->
            Walked = [Form || {Form, _Line} <- walk(Forms)],
            case lfe_comp:forms(Walked, [return, binary, {source, File}, {parse_transform, ?MODULE} | Options]) of
                {ok, [{ok, _Module, Binary, _} | _], _} -> {ok, Binary};
                _ -> error
            end;
        _ ->
            error
    catch
        _:_ -> error
    end.

%% ---------------------------------------------------------------------
%% Reading

%% Returns {ok, [{Form, Line}], Tokens}, with every form that starts a line
%% below the top level wrapped as (worlds-at Line ...).
read(File) ->
    {ok, Text} = file:read_file(File),
    case lfe_scan:string(unicode:characters_to_list(Text)) of
        {ok, Tokens, _} ->
            case forms(wrap(Tokens), []) of
                {ok, Forms} -> {ok, Forms, Tokens};
                Error -> Error
            end;
        {error, Error, _} ->
            {error, Error}
    end.

%% Stack holds one entry for each open bracket: true if the wrapper opened
%% before it needs closing after it.
wrap(Tokens) -> wrap(Tokens, 0, [], []).

wrap([], _Previous, _Stack, Acc) ->
    lists:reverse(Acc);
wrap([Token | Tokens], Previous, Stack, Acc) ->
    Line = element(2, Token),
    Type = element(1, Token),
    First = Line =/= Previous andalso Stack =/= [],
    Open = [{number, Line, Line}, {symbol, Line, ?AT}, {'(', Line}],
    if
        First andalso (Type =:= '(' orelse Type =:= '[') ->
            wrap(Tokens, Line, [true | Stack], [Token | Open ++ Acc]);
        First andalso (Type =:= symbol orelse Type =:= number orelse Type =:= string orelse Type =:= binary) ->
            wrap(Tokens, Line, Stack, [{')', Line}, Token | Open ++ Acc]);
        First andalso Type =:= '\'' ->
            case Tokens of
                [{Bracket, _} = Next | Rest] when Bracket =:= '('; Bracket =:= '['; Bracket =:= '#(';
                                                  Bracket =:= '#B('; Bracket =:= '#M(' ->
                    wrap(Rest, Line, [true | Stack], [Next, Token | Open ++ Acc]);
                [{Atom, _, _} = Next | Rest] when Atom =:= symbol; Atom =:= number; Atom =:= string; Atom =:= binary ->
                    wrap(Rest, Line, Stack, [{')', Line}, Next, Token | Open ++ Acc]);
                _ ->
                    wrap(Tokens, Line, Stack, [Token | Acc])
            end;
        Type =:= '(' orelse Type =:= '[' orelse Type =:= '#(' orelse Type =:= '#B(' orelse Type =:= '#M(' ->
            wrap(Tokens, Line, [false | Stack], [Token | Acc]);
        (Type =:= ')' orelse Type =:= ']') andalso Stack =:= [] ->
            wrap(Tokens, Line, Stack, [Token | Acc]);
        Type =:= ')' orelse Type =:= ']' ->
            [Wrapped | Rest] = Stack,
            Close = case Wrapped of
                        true -> [{')', Line}];
                        false -> []
                    end,
            wrap(Tokens, Line, Rest, Close ++ [Token | Acc]);
        true ->
            wrap(Tokens, Line, Stack, [Token | Acc])
    end.

forms([], Acc) ->
    {ok, lists:reverse(Acc)};
forms(Tokens, Acc) ->
    case lfe_parse:sexpr(Tokens) of
        {ok, Line, Form, Rest} -> forms(Rest, [{Form, Line} | Acc]);
        {more, _} -> {error, missing_token};
        {error, Error, _} -> {error, Error}
    end.

%% ---------------------------------------------------------------------
%% Walking

walk(Forms) ->
    put({?MODULE, macros}, [Name || {[defmacro, Name | _], _} <- Forms]),
    put({?MODULE, functions}, [Name || {[defun, Name | _], _} <- Forms]),
    [{top(Form, Line), Line} || {Form, Line} <- Forms].

%% A defun is either (defun name (args) body...) or (defun name clauses...).
%% head/1 marks the line of each of the function's clauses.
top([defun, Name, Args0 | Body0] = Form, Line) ->
    Args = strip(Args0),
    case arguments(Args) of
        true ->
            {Meta, Body} = meta(Body0),
            [defun, Name, Args | Meta ++ [head(Line) | function_body(Args, Body, Line)]];
        false ->
            {Meta, Clauses} = meta(tl(tl(Form))),
            [defun, Name | Meta ++ [clause(C, Line, top) || C <- Clauses]]
    end;
top(Form, _Line) ->
    strip(Form).

arguments(Args) -> is_list(Args) andalso lists:all(fun is_atom/1, Args).

%% A function reports its parameters on its line, and announces that line if
%% its body starts on the same line.
function_body(Args, Body, Line) ->
    own_line(Body, Line) ++ [var(Line, V) || V <- list_vars(Args)] ++ body(Body, Line).

own_line([[?AT | _] | _], _Line) -> [];
own_line(_, Line) -> [line(Line)].

%% Leading doc strings and specs stay first, where LFE looks for them.
meta([First0 | Rest] = Body) when Rest =/= [] ->
    case strip(First0) of
        [spec | _] = First -> {Meta, Body1} = meta(Rest), {[First | Meta], Body1};
        [C | _] = First when is_integer(C) -> {Meta, Body1} = meta(Rest), {[First | Meta], Body1};
        _ -> {[], Body}
    end;
meta(Body) ->
    {[], Body}.

%% A clause is (patterns [guard] body...). A function clause reports its
%% patterns' variables as parameters, and announces its line when it runs.
%% A top-level function's clause also marks its line with head/1. Other
%% clauses announce their line if they start one.
clause(Clause0, Current, Mode) ->
    {Line, [Pattern0 | Rest]} = unwrap(Clause0, Current),
    {Guards, Body} = case Rest of
                         [Guard | Body1] ->
                             case unwrap1(Guard) of
                                 ['when' | _] -> {[strip(Guard)], Body1};
                                 _ -> {[], Rest}
                             end;
                         [] ->
                             {[], []}
                     end,
    Pattern = strip(Pattern0),
    Wrapped = Clause0 =/= unwrap1(Clause0),
    {Start, Vars} = case Mode of
                        top -> {[head(Line) | own_line(Body, Line)], list_vars(Pattern)};
                        function -> {own_line(Body, Line), list_vars(Pattern)};
                        other when Wrapped -> {own_line(Body, Line), vars(Pattern)};
                        other -> {[], vars(Pattern)}
                    end,
    [Pattern | Guards] ++ Start ++ [var(Line, V) || V <- Vars] ++ body(Body, Line).

body(Expressions, Current) -> [expr(E, Current) || E <- Expressions].

expr([?AT, Line, X], _Current) -> [progn, line(Line), expr1(X, Line)];
expr(X, Current) -> expr1(X, Current).

expr1([Head | Args] = X, Current) when is_atom(Head) -> form(Head, Args, X, Current);
expr1(X, _Current) -> strip(X).

form(quote, _, X, _) ->
    strip(X);
form(lambda, [Args0 | Body], _, Current) ->
    Args = strip(Args0),
    [lambda, Args | function_body(Args, Body, Current)];
form('match-lambda', Clauses, _, Current) ->
    ['match-lambda' | [clause(C, Current, function) || C <- Clauses]];
form('let', [Bindings0 | Body], _, Current) ->
    {Bindings, Vars} = lists:unzip([binding(B, Current) || B <- unwrap1(Bindings0)]),
    ['let', Bindings | lists:append(Vars)] ++ body(Body, Current);
%% In let*, each binding's variables are sent before the next binding runs,
%% through a binding to _ for each one.
form('let*', [Bindings0 | Body], _, Current) ->
    Bindings = lists:append([[Binding | [['_', Var] || Var <- Vars]]
                             || {Binding, Vars} <- [binding(B, Current) || B <- unwrap1(Bindings0)]]),
    ['let*', Bindings | body(Body, Current)];
form(Flet, [Definitions | Body], _, Current) when Flet =:= flet; Flet =:= 'flet*'; Flet =:= fletrec ->
    [Flet, [local_function(D, Current) || D <- unwrap1(Definitions)] | body(Body, Current)];
form(progn, Body, _, Current) ->
    [progn | body(Body, Current)];
form('if', Args, _, Current) ->
    ['if' | body(Args, Current)];
form('case', [E | Clauses], _, Current) ->
    ['case', expr(E, Current) | [clause(C, Current, other) || C <- Clauses]];
form('receive', Clauses, _, Current) ->
    ['receive' | [receive_clause(C, Current) || C <- Clauses]];
form('cond', Clauses, _, Current) ->
    ['cond' | [cond_clause(C, Current) || C <- Clauses]];
form('try', [E | Sections], _, Current) ->
    ['try', expr(E, Current) | [try_section(S, Current) || S <- Sections]];
form('catch', Body, _, Current) ->
    ['catch' | body(Body, Current)];
form(F, Args, _, Current) when F =:= funcall; F =:= call; F =:= tuple; F =:= list;
                               F =:= cons; F =:= 'andalso'; F =:= 'orelse'; F =:= '++';
                               F =:= map; F =:= '!'; F =:= 'list*' ->
    [F | body(Args, Current)];
%% (io:format "~p~n" (list x)) on line 7 becomes
%% (call 'worlds_stdout 'print_at 7 'io 'format (list "~p~n" (list x))),
%% so the group leader can send the print with its line.
form(Head, Args, _, Current) when Head =:= 'io:format'; Head =:= 'io:fwrite'; Head =:= 'io:put_chars';
                                  Head =:= 'io:nl'; Head =:= 'io:write'; Head =:= 'lfe_io:format';
                                  Head =:= 'lfe_io:print'; Head =:= 'lfe_io:prettyprint' ->
    [Module, Function] = string:split(atom_to_list(Head), ":"),
    [call, [quote, worlds_stdout], [quote, print_at], Current,
     [quote, list_to_atom(Module)], [quote, list_to_atom(Function)], [list | body(Args, Current)]];
form(Head, Args, X, Current) ->
    Name = atom_to_list(Head),
    Record = lists:prefix("make-", Name) orelse lists:prefix("set-", Name),
    case callable(Head, length(Args)) of
        true when Record -> [Head | record_args(Args, Current)];
        true -> [Head | body(Args, Current)];
        false -> strip(X)
    end.

%% A head is a call if it is remote, one of the module's functions, a BIF or
%% one of LFE's core functions. Anything else may be a macro whose arguments
%% aren't code, so it is left alone.
callable(Head, Arity) ->
    Name = atom_to_list(Head),
    not lists:member(Head, ?OPAQUE) andalso
        not lists:member(Head, get({?MODULE, macros})) andalso
        (lists:member($:, Name)
         orelse lists:member(Head, get({?MODULE, functions}))
         orelse erl_internal:bif(Head, Arity)
         orelse erl_internal:arith_op(Head, Arity)
         orelse erl_internal:comp_op(Head, Arity)
         orelse erl_internal:bool_op(Head, Arity)
         orelse lfe_internal:is_core_func(Head, Arity)
         orelse lists:prefix("make-", Name) orelse lists:prefix("set-", Name)).

%% Record macros take field names, then values. Only the values are code.
record_args([V], Current) -> [expr(V, Current)];
record_args([K, V | T], Current) -> [strip(K), expr(V, Current) | record_args(T, Current)];
record_args([], _) -> [].

%% A binding on its own line announces its line before its value runs. Its
%% variables are reported at the start of the body.
binding(Binding0, Current) ->
    {Line, Binding} = unwrap(Binding0, Current),
    Own = Binding =/= Binding0,
    case Binding of
        [Pattern0, Guard, E] ->
            Pattern = strip(Pattern0),
            {[Pattern, strip(Guard), value(E, Line, Own)], [var(Line, V) || V <- vars(Pattern)]};
        [Pattern0, E] ->
            Pattern = strip(Pattern0),
            {[Pattern, value(E, Line, Own)], [var(Line, V) || V <- vars(Pattern)]};
        _ ->
            {strip(Binding), []}
    end.

value([?AT | _] = E, Line, _) -> expr(E, Line);
value(E, Line, true) -> [progn, line(Line), expr(E, Line)];
value(E, Line, false) -> expr(E, Line).

local_function(Definition0, Current) ->
    {Line, [Name, Args0 | Body] = Definition} = unwrap(Definition0, Current),
    Args = unwrap1(Args0),
    case arguments(Args) of
        true -> [Name, Args | function_body(Args, Body, Line)];
        false -> [Name | [clause(C, Line, function) || C <- tl(Definition)]]
    end.

receive_clause(Clause, Current) ->
    case unwrap1(Clause) of
        ['after', Timeout | Body] -> ['after', expr(Timeout, Current) | body(Body, Current)];
        _ -> clause(Clause, Current, other)
    end.

%% A cond clause on its own line announces its line before its test.
cond_clause(Clause0, Current) ->
    {Line, Clause} = unwrap(Clause0, Current),
    Own = Clause =/= Clause0,
    case [unwrap1(hd(Clause)) | tl(Clause)] of
        ['else' | Body] ->
            ['else' | body(Body, Line)];
        [['?=', Pattern0 | _] = Test | Body] ->
            Pattern = strip(Pattern0),
            [strip(Test) | [var(Line, V) || V <- vars(Pattern)] ++ body(Body, Line)];
        [_ | Body] ->
            [value(hd(Clause), Line, Own) | body(Body, Line)]
    end.

try_section(Section, Current) ->
    case unwrap1(Section) of
        ['case' | Clauses] -> ['case' | [clause(C, Current, other) || C <- Clauses]];
        ['catch' | Clauses] -> ['catch' | [clause(C, Current, other) || C <- Clauses]];
        ['after' | Body] -> ['after' | body(Body, Current)];
        Other -> strip(Other)
    end.

line(N) -> [call, [quote, worlds_trace], [quote, line], N].
head(N) -> [call, [quote, worlds_trace], [quote, head], N].
var(Line, V) -> [call, [quote, worlds_trace], [quote, var], Line, [quote, V], V].

unwrap([?AT, Line, X], _Current) -> {Line, X};
unwrap(X, Current) -> {Current, X}.

unwrap1([?AT, _, X]) -> X;
unwrap1(X) -> X.

strip([?AT, _, X]) -> strip(X);
strip(L) when is_list(L) -> strip_list(L);
strip(T) when is_tuple(T) -> list_to_tuple(strip_list(tuple_to_list(T)));
strip(M) when is_map(M) -> maps:from_list([{strip(K), strip(V)} || {K, V} <- maps:to_list(M)]);
strip(X) -> X.

strip_list([]) -> [];
strip_list([H | T]) when is_list(T) -> [strip(H) | strip_list(T)];
strip_list([H | T]) -> [strip(H) | strip(T)].

%% The variables bound by a pattern, and by a list of patterns.
vars(Pattern) -> lists:usort(pattern_vars(Pattern)).
list_vars(Patterns) -> lists:usort(lists:append([pattern_vars(P) || P <- Patterns])).

pattern_vars(A) when is_atom(A) ->
    case atom_to_list(A) of
        "_" ++ _ -> [];
        _ when A =:= true; A =:= false; A =:= '()' -> [];
        _ -> [A]
    end;
pattern_vars([quote | _]) -> [];
pattern_vars([H | T]) when H =:= tuple; H =:= list; H =:= cons; H =:= 'list*'; H =:= '=' ->
    lists:append([pattern_vars(X) || X <- T]);
pattern_vars([binary | Segments]) ->
    lists:append([case S of [V | _] -> pattern_vars(V); V -> pattern_vars(V) end || S <- Segments]);
pattern_vars([map | Pairs]) ->
    lists:append([pattern_vars(V) || {_, V} <- pairs(Pairs)]);
%% Record patterns, such as (match-point x px y py), give field and pattern pairs.
pattern_vars([H | T]) when is_atom(H), is_list(T) ->
    lists:append([pattern_vars(V) || {_, V} <- pairs(T)]);
pattern_vars(L) when is_list(L) ->
    lists:append([pattern_vars(X) || X <- L, not is_integer(X)]);
pattern_vars(_) ->
    [].

pairs([K, V | T]) -> [{K, V} | pairs(T)];
pairs(_) -> [].

%% ---------------------------------------------------------------------
%% Renumbering the generated Erlang code

%% Every node after a line, head or var call takes that call's line. head
%% calls only mark a function's line, so they are dropped.
parse_transform(Forms, _Options) ->
    [renumber_form(F) || F <- Forms].

renumber_form({function, Anno, Name, Arity, Clauses0}) ->
    Clauses = [renumber_clause(C) || C <- Clauses0],
    Line = case Clauses of
               [{clause, ClauseAnno, _, _, _} | _] -> erl_anno:line(ClauseAnno);
               _ -> erl_anno:line(Anno)
           end,
    {function, erl_anno:set_line(Line, Anno), Name, Arity, Clauses};
renumber_form(Form) ->
    Form.

renumber_clause({clause, Anno, _, _, _} = Clause0) ->
    Start = case first_marker(Clause0) of
                none -> erl_anno:line(Anno);
                N -> N
            end,
    {Clause, _} = renumber(Clause0, Start),
    Clause.

first_marker({call, _, {remote, _, {atom, _, worlds_trace}, {atom, _, F}}, [{integer, _, N} | _]})
  when F =:= head; F =:= line ->
    N;
first_marker(T) when is_tuple(T) -> first_marker(tuple_to_list(T));
first_marker([H | T]) ->
    case first_marker(H) of
        none -> first_marker(T);
        N -> N
    end;
first_marker(_) ->
    none.

renumber({call, Anno, {remote, _, {atom, _, worlds_trace}, {atom, _, head}}, [{integer, _, N}]}, _Current) ->
    {{atom, generated(N, Anno), ok}, N};
renumber({call, Anno, {remote, _, {atom, _, worlds_trace}, {atom, _, F}}, [{integer, _, N} | _]} = Call, _Current)
  when F =:= line; F =:= var ->
    {set_all(Call, generated(N, Anno)), N};
renumber({bin_element, Anno, E0, S0, T}, Current) ->
    {E, C1} = renumber(E0, Current),
    {S, C2} = renumber(S0, C1),
    {{bin_element, erl_anno:set_line(Current, Anno), E, S, T}, C2};
renumber(T, Current) when is_tuple(T), tuple_size(T) >= 2, is_atom(element(1, T)) ->
    [Tag, Anno | Rest0] = tuple_to_list(T),
    Anno1 = case is_anno(Anno) of
                true -> erl_anno:set_line(Current, Anno);
                false -> Anno
            end,
    {Rest, C} = renumber_list(Rest0, Current),
    {list_to_tuple([Tag, Anno1 | Rest]), C};
renumber(L, Current) when is_list(L) ->
    renumber_list(L, Current);
renumber(X, Current) ->
    {X, Current}.

renumber_list([], Current) ->
    {[], Current};
renumber_list([H0 | T0], Current) ->
    {H, C1} = renumber(H0, Current),
    {T, C2} = renumber_list(T0, C1),
    {[H | T], C2}.

%% Generated, so the compiler doesn't warn about the code the walk adds.
generated(Line, Anno) -> erl_anno:set_generated(true, erl_anno:set_line(Line, Anno)).

set_all(T, Anno) when is_tuple(T), tuple_size(T) >= 2, is_atom(element(1, T)) ->
    [Tag, A | Rest] = tuple_to_list(T),
    A1 = case is_anno(A) of
             true -> Anno;
             false -> A
         end,
    list_to_tuple([Tag, A1 | [set_all(X, Anno) || X <- Rest]]);
set_all(L, Anno) when is_list(L) -> [set_all(X, Anno) || X <- L];
set_all(X, _) -> X.

is_anno(A) when is_integer(A) -> true;
is_anno(A) when is_list(A) -> lists:keymember(location, 1, A);
is_anno(_) -> false.
