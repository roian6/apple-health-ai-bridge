alter table sync_runs add column origin text
    check (origin in ('direct', 'mailbox', 'fixture'));

alter table receiver_service add column dropped_events integer not null default 0;

update receiver_http set client_version = null
where client_version not in (
    'iOS/1.2.2-b57', 'iOS/1.2.3-b58', 'iOS/1.2.4-b59', 'iOS/1.2.4-b60'
);
