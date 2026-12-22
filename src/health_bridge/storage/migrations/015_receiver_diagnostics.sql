create table receiver_http (
    minute integer not null,
    route text not null,
    status integer not null,
    reason text not null,
    count integer not null,
    replays integer not null,
    under_100_ms integer not null,
    over_1s integer not null,
    last_at integer not null,
    client_version text,
    primary key (minute, route, status, reason)
) without rowid;

create table receiver_service (
    singleton integer primary key check (singleton = 1),
    started_at integer not null,
    heartbeat integer not null,
    stopped integer not null check (stopped in (0, 1))
);
