alter table sync_runs add column direct_token_id integer
    references receiver_tokens(receiver_token_id) on delete set null;

create index idx_sync_runs_direct_pairing on sync_runs(direct_token_id)
    where direct_token_id is not null;
