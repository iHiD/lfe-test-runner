#!/usr/bin/env escript
%% Rewrites (maze:move) on line 7 of main.lfe into (maze:move-at 7), so that each call carries its line.

main([Dir]) ->
    File = filename:join(Dir, "main.lfe"),
    {ok, Source} = file:read_file(File),
    Lines = lists:enumerate(binary:split(Source, <<"\n">>, [global])),
    Rewritten = [re:replace(Text, "\\(maze:([a-z?-]+)", ["(maze:\\1-at ", integer_to_list(Line)], [global])
                 || {Line, Text} <- Lines],
    ok = file:write_file(File, lists:join("\n", Rewritten)).
