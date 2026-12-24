-module(s3_checks_ffi).
%% An HTTP server on a free local port that answers every request with the status
%% in its path, /<bucket>/<status>, or /<bucket>/<status>.<code> to name an S3 error
%% in the body. It lives as long as its owner.
-export([start/0]).
start() ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {packet, http_bin}, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn_link(fun() -> receive go -> accept(Listen) end end),
    ok = gen_tcp:controlling_process(Listen, Pid),
    Pid ! go,
    Port.
accept(Listen) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    {ok, {http_request, _, {abs_path, Path}, _}} = gen_tcp:recv(Socket, 0),
    [Status | Code] = binary:split(lists:last(binary:split(hd(binary:split(Path, <<"?">>)), <<"/">>, [global])), <<".">>),
    Body = [[<<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>">>, Code, <<"</Code><Message>No.</Message><Key>k</Key><RequestId>1</RequestId><HostId>h</HostId></Error>">>] || Code =/= []],
    ok = headers(Socket),
    ok = gen_tcp:send(Socket, [<<"HTTP/1.1 ">>, Status, <<" Answer\r\nContent-Length: ">>, integer_to_binary(iolist_size(Body)), <<"\r\nConnection: close\r\n\r\n">>, Body]),
    gen_tcp:close(Socket),
    accept(Listen).
headers(Socket) ->
    case gen_tcp:recv(Socket, 0) of
        {ok, http_eoh} -> ok;
        {ok, _} -> headers(Socket)
    end.
