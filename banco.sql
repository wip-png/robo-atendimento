-- Atendimento: banco, segurança e robô do Teams
-- Roda inteiro de novo sem quebrar nada (idempotente).

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

-- ============ TABELAS ============
create table if not exists public.membros (
  id uuid primary key references auth.users on delete cascade,
  nome text not null,
  created_at timestamptz default now()
);

create table if not exists public.config (
  id int primary key default 1 check (id = 1),
  gemini_key text,
  gemini_modelo text default 'gemini-flash-latest',
  teams_webhook text,
  canal_contexto text,
  resumo_hora int default 9,
  lembrete_horas int default 3,
  site_url text,
  ultimo_resumo date,
  codigo_convite text
);

create table if not exists public.pautas (
  id bigint generated always as identity primary key,
  titulo text not null,
  contexto text,
  pauta text,
  formato text,
  por_que_agora text,
  fontes jsonb default '[]'::jsonb,
  busca text,
  status text default 'sugerida' check (status in ('sugerida','aceita','descartada')),
  criado_por uuid default auth.uid(),
  created_at timestamptz default now()
);

create table if not exists public.jobs (
  id bigint generated always as identity primary key,
  titulo text not null,
  descricao text,
  texto text,
  responsavel uuid references public.membros(id),
  criado_por uuid default auth.uid(),
  prazo timestamptz not null,
  status text default 'a_fazer' check (status in ('a_fazer','fazendo','revisao','publicado')),
  pauta_id bigint references public.pautas(id) on delete set null,
  lembrete_enviado boolean default false,
  estouro_avisado_em timestamptz,
  entregue_em timestamptz,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

create table if not exists public.eventos (
  id bigint generated always as identity primary key,
  job_id bigint references public.jobs(id) on delete cascade,
  tipo text,
  texto text,
  autor uuid default auth.uid(),
  created_at timestamptz default now()
);

insert into public.config (id, codigo_convite, site_url)
values (1, upper(substr(md5(random()::text), 1, 6)), 'https://alanmatosdebarros-png.github.io/atendimento/')
on conflict (id) do update set site_url = excluded.site_url;

-- ============ AJUDANTES ============
create or replace function public.eh_membro() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.membros where id = auth.uid());
$$;

create or replace function public.nome_de(u uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nome from public.membros where id = u), 'Alguém');
$$;

create or replace function public.tempo_humano(i interval) returns text
language plpgsql immutable as $$
declare s int := abs(extract(epoch from i))::int; d int; h int; m int;
begin
  d := s / 86400; h := (s % 86400) / 3600; m := (s % 3600) / 60;
  if d > 0 then
    return d || case when d = 1 then ' dia' else ' dias' end || case when h > 0 then ' e ' || h || 'h' else '' end;
  elsif h > 0 then
    return h || 'h' || case when m > 0 then lpad(m::text, 2, '0') else '' end;
  else
    return greatest(m, 1) || ' min';
  end if;
end $$;

create or replace function public.fmt_prazo(t timestamptz) returns text
language sql stable as $$
  select (array['dom','seg','ter','qua','qui','sex','sáb'])[extract(dow from t at time zone 'America/Sao_Paulo')::int + 1]
         || ', ' || to_char(t at time zone 'America/Sao_Paulo', 'DD/MM "às" HH24:MI');
$$;

-- ============ TEAMS ============
-- Cada linha do corpo vira um bloco. Linha começando com "# " vira subtítulo.
create or replace function public.robo_teams(titulo text, corpo text, cor text default 'Default')
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare
  c public.config; blocos jsonb; linha text; acoes jsonb := '[]'::jsonb; req bigint;
begin
  select * into c from public.config where id = 1;
  if c.teams_webhook is null or c.teams_webhook = '' then return null; end if;
  blocos := jsonb_build_array(jsonb_build_object('type','TextBlock','text',titulo,'weight','Bolder','size','Medium','wrap',true,'color',cor));
  foreach linha in array string_to_array(coalesce(corpo,''), E'\n') loop
    if trim(linha) = '' then continue; end if;
    if left(linha, 2) = '# ' then
      blocos := blocos || jsonb_build_object('type','TextBlock','text',substr(linha,3),'weight','Bolder','wrap',true,'spacing','Medium');
    else
      blocos := blocos || jsonb_build_object('type','TextBlock','text',linha,'wrap',true,'spacing','Small');
    end if;
  end loop;
  if coalesce(c.site_url,'') like 'http%' then
    acoes := jsonb_build_array(jsonb_build_object('type','Action.OpenUrl','title','Abrir o quadro','url',c.site_url));
  end if;
  select net.http_post(
    url := c.teams_webhook,
    body := jsonb_build_object('type','message','attachments', jsonb_build_array(jsonb_build_object(
      'contentType','application/vnd.microsoft.card.adaptive',
      'contentUrl', null,
      'content', jsonb_build_object(
        '$schema','http://adaptivecards.io/schemas/adaptive-card.json',
        'type','AdaptiveCard','version','1.4',
        'body', blocos, 'actions', acoes)))),
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 10000
  ) into req;
  return req;
end $$;

-- ============ GATILHOS DOS JOBS ============
create or replace function public.jobs_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare lh int;
begin
  select coalesce(lembrete_horas, 3) into lh from public.config where id = 1;
  if tg_op = 'INSERT' then
    new.lembrete_enviado := (new.prazo - now()) <= make_interval(hours => lh);
  else
    new.updated_at := now();
    if new.prazo is distinct from old.prazo then
      new.lembrete_enviado := (new.prazo - now()) <= make_interval(hours => lh);
      new.estouro_avisado_em := null;
    end if;
    if new.status = 'publicado' and old.status <> 'publicado' then new.entregue_em := now(); end if;
    if new.status <> 'publicado' and old.status = 'publicado' then new.entregue_em := null; end if;
  end if;
  return new;
end $$;

create or replace function public.jobs_depois() returns trigger
language plpgsql security definer set search_path = public as $$
declare rotulos jsonb := '{"a_fazer":"A fazer","fazendo":"Fazendo","revisao":"Revisão","publicado":"Publicado"}';
        quem text := public.nome_de(auth.uid());
begin
  if tg_op = 'INSERT' then
    insert into public.eventos (job_id, tipo, texto, autor)
    values (new.id, 'criado', quem || ' criou o job. Responsável: ' || public.nome_de(new.responsavel) || '. Prazo: ' || public.fmt_prazo(new.prazo) || '.', auth.uid());
    perform public.robo_teams(
      '🎯 ' || public.nome_de(new.responsavel) || ' pegou um job',
      '**' || new.titulo || '**' || E'\n' ||
      'O que vai fazer: ' || coalesce(nullif(trim(new.descricao), ''), 'sem descrição') || E'\n' ||
      'Prazo: ' || public.fmt_prazo(new.prazo) || ' (em ' || public.tempo_humano(new.prazo - now()) || ')',
      'Accent');
    return new;
  end if;

  if new.responsavel is distinct from old.responsavel then
    insert into public.eventos (job_id, tipo, texto, autor)
    values (new.id, 'responsavel', quem || ' passou o job para ' || public.nome_de(new.responsavel) || '.', auth.uid());
    perform public.robo_teams(
      '🎯 ' || public.nome_de(new.responsavel) || ' pegou um job',
      '**' || new.titulo || '**' || E'\n' ||
      'O que vai fazer: ' || coalesce(nullif(trim(new.descricao), ''), 'sem descrição') || E'\n' ||
      'Prazo: ' || public.fmt_prazo(new.prazo) ||
      case when new.prazo > now() then ' (em ' || public.tempo_humano(new.prazo - now()) || ')' else ' (já estourado)' end,
      'Accent');
  end if;

  if new.prazo is distinct from old.prazo then
    insert into public.eventos (job_id, tipo, texto, autor)
    values (new.id, 'prazo', quem || ' mudou o prazo para ' || public.fmt_prazo(new.prazo) || '.', auth.uid());
  end if;

  if new.status is distinct from old.status then
    insert into public.eventos (job_id, tipo, texto, autor)
    values (new.id, 'status', quem || ' moveu para ' || (rotulos ->> new.status) || '.', auth.uid());
    if new.status = 'publicado' then
      perform public.robo_teams(
        '✅ ' || public.nome_de(new.responsavel) || ' entregou',
        '**' || new.titulo || '**' || E'\n' ||
        case when new.entregue_em <= new.prazo
             then 'Dentro do prazo, com ' || public.tempo_humano(new.prazo - new.entregue_em) || ' de folga.'
             else 'Fora do prazo: atrasou ' || public.tempo_humano(new.entregue_em - new.prazo) || '.' end,
        case when new.entregue_em <= new.prazo then 'Good' else 'Warning' end);
    end if;
  end if;
  return new;
end $$;

drop trigger if exists jobs_antes on public.jobs;
create trigger jobs_antes before insert or update on public.jobs
  for each row execute function public.jobs_antes();

drop trigger if exists jobs_depois on public.jobs;
create trigger jobs_depois after insert or update on public.jobs
  for each row execute function public.jobs_depois();

-- ============ RONDA DO ROBÔ (a cada 10 min) ============
create or replace function public.robo_ronda() returns void
language plpgsql security definer set search_path = public as $$
declare
  c public.config; r record; agora_sp timestamp := now() at time zone 'America/Sao_Paulo';
  txt text; n_atr int; n_hoje int;
begin
  select * into c from public.config where id = 1;

  -- Lembrete antes do prazo
  for r in
    select j.*, public.nome_de(j.responsavel) as nome from public.jobs j
    where j.status <> 'publicado' and not j.lembrete_enviado and j.prazo > now()
      and j.prazo - now() <= make_interval(hours => coalesce(c.lembrete_horas, 3))
  loop
    perform public.robo_teams(
      '⏰ Faltam ' || public.tempo_humano(r.prazo - now()) || ' para o prazo',
      '**' || r.titulo || '** está com ' || r.nome || '.' || E'\n' ||
      'Status: ' || case r.status when 'a_fazer' then 'A fazer' when 'fazendo' then 'Fazendo' else 'Revisão' end || '. Prazo: ' || public.fmt_prazo(r.prazo) || '.',
      'Warning');
    update public.jobs set lembrete_enviado = true where id = r.id;
    insert into public.eventos (job_id, tipo, texto, autor)
    values (r.id, 'robo', 'Robô cobrou no Teams: faltavam ' || public.tempo_humano(r.prazo - now()) || '.', null);
  end loop;

  -- Prazo estourado (avisa e repete a cada 24h enquanto não entregar)
  for r in
    select j.*, public.nome_de(j.responsavel) as nome from public.jobs j
    where j.status <> 'publicado' and j.prazo < now()
      and (j.estouro_avisado_em is null or j.estouro_avisado_em < now() - interval '24 hours')
  loop
    perform public.robo_teams(
      '🚨 Prazo estourado',
      '**' || r.titulo || '** está com ' || r.nome || ' e atrasou ' || public.tempo_humano(now() - r.prazo) || '.' || E'\n' ||
      'O prazo era ' || public.fmt_prazo(r.prazo) || '.',
      'Attention');
    update public.jobs set estouro_avisado_em = now() where id = r.id;
    insert into public.eventos (job_id, tipo, texto, autor)
    values (r.id, 'robo', 'Robô cobrou no Teams: prazo estourado há ' || public.tempo_humano(now() - r.prazo) || '.', null);
  end loop;

  -- Resumo diário
  if c.resumo_hora is not null and extract(hour from agora_sp) >= c.resumo_hora
     and (c.ultimo_resumo is null or c.ultimo_resumo < agora_sp::date) then
    txt := '';
    select count(*) into n_atr from public.jobs where status <> 'publicado' and prazo < now();
    select count(*) into n_hoje from public.jobs where status <> 'publicado' and prazo >= now()
      and (prazo at time zone 'America/Sao_Paulo')::date = agora_sp::date;
    if n_atr > 0 then
      txt := txt || '# Atrasados (' || n_atr || ')' || E'\n';
      for r in select j.titulo, j.prazo, public.nome_de(j.responsavel) as nome from public.jobs j
               where j.status <> 'publicado' and j.prazo < now() order by j.prazo loop
        txt := txt || '• ' || r.titulo || ' · ' || r.nome || ' · atrasado há ' || public.tempo_humano(now() - r.prazo) || E'\n';
      end loop;
    end if;
    if n_hoje > 0 then
      txt := txt || '# Vencem hoje (' || n_hoje || ')' || E'\n';
      for r in select j.titulo, j.prazo, public.nome_de(j.responsavel) as nome from public.jobs j
               where j.status <> 'publicado' and j.prazo >= now()
                 and (j.prazo at time zone 'America/Sao_Paulo')::date = agora_sp::date order by j.prazo loop
        txt := txt || '• ' || r.titulo || ' · ' || r.nome || ' · até ' || to_char(r.prazo at time zone 'America/Sao_Paulo', 'HH24:MI') || E'\n';
      end loop;
    end if;
    if exists (select 1 from public.jobs where status <> 'publicado') then
      txt := txt || '# Em aberto por pessoa' || E'\n';
      for r in select public.nome_de(responsavel) as nome, count(*) as n from public.jobs
               where status <> 'publicado' group by responsavel order by 2 desc loop
        txt := txt || r.nome || ': ' || r.n || E'\n';
      end loop;
    else
      txt := 'Nenhum job aberto.';
    end if;
    perform public.robo_teams('☀️ Resumo do dia', txt, 'Default');
    update public.config set ultimo_resumo = agora_sp::date where id = 1;
  end if;
end $$;

-- ============ ENTRADA NO TIME E TESTE ============
create or replace function public.entrar_no_time(p_nome text, p_codigo text) returns text
language plpgsql security definer set search_path = public as $$
declare n int; cod text;
begin
  if auth.uid() is null then return 'sem_login'; end if;
  select count(*) into n from public.membros;
  select codigo_convite into cod from public.config where id = 1;
  if n > 0 and not exists (select 1 from public.membros where id = auth.uid())
     and upper(trim(coalesce(p_codigo, ''))) <> upper(cod) then
    return 'codigo_invalido';
  end if;
  insert into public.membros (id, nome) values (auth.uid(), trim(p_nome))
  on conflict (id) do update set nome = excluded.nome;
  return 'ok';
end $$;

create or replace function public.robo_teste() returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not public.eh_membro() then raise exception 'sem acesso'; end if;
  return public.robo_teams('✅ Robô conectado', 'Teste feito por ' || public.nome_de(auth.uid()) || '. Os avisos vão chegar neste canal.', 'Good');
end $$;

create or replace function public.robo_resposta(req bigint) returns int
language plpgsql security definer set search_path = public as $$
declare s int;
begin
  if not public.eh_membro() then raise exception 'sem acesso'; end if;
  select status_code into s from net._http_response where id = req;
  return s;
end $$;

revoke execute on function public.robo_teams(text, text, text) from public, anon, authenticated;
revoke execute on function public.robo_ronda() from public, anon, authenticated;

-- ============ ACESSO PELA API ============
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on public.membros, public.config, public.pautas, public.jobs, public.eventos to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function public.eh_membro(), public.entrar_no_time(text, text), public.robo_teste(), public.robo_resposta(bigint) to authenticated;

-- ============ SEGURANÇA (só membros do time) ============
alter table public.membros enable row level security;
alter table public.config  enable row level security;
alter table public.pautas  enable row level security;
alter table public.jobs    enable row level security;
alter table public.eventos enable row level security;

drop policy if exists membros_ver on public.membros;
create policy membros_ver on public.membros for select to authenticated using (public.eh_membro());
drop policy if exists membros_editar on public.membros;
create policy membros_editar on public.membros for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists config_ver on public.config;
create policy config_ver on public.config for select to authenticated using (public.eh_membro());
drop policy if exists config_editar on public.config;
create policy config_editar on public.config for update to authenticated using (public.eh_membro()) with check (public.eh_membro());

drop policy if exists pautas_tudo on public.pautas;
create policy pautas_tudo on public.pautas for all to authenticated using (public.eh_membro()) with check (public.eh_membro());
drop policy if exists jobs_tudo on public.jobs;
create policy jobs_tudo on public.jobs for all to authenticated using (public.eh_membro()) with check (public.eh_membro());
drop policy if exists eventos_tudo on public.eventos;
create policy eventos_tudo on public.eventos for all to authenticated using (public.eh_membro()) with check (public.eh_membro());

-- ============ ARQUIVOS ============
insert into storage.buckets (id, name, public) values ('arquivos', 'arquivos', false)
on conflict (id) do nothing;
drop policy if exists arquivos_time on storage.objects;
create policy arquivos_time on storage.objects for all to authenticated
  using (bucket_id = 'arquivos' and public.eh_membro())
  with check (bucket_id = 'arquivos' and public.eh_membro());

-- ============ TEMPO REAL ============
do $$ begin
  begin alter publication supabase_realtime add table public.jobs;    exception when others then null; end;
  begin alter publication supabase_realtime add table public.pautas;  exception when others then null; end;
  begin alter publication supabase_realtime add table public.eventos; exception when others then null; end;
end $$;

-- ============ AGENDA DO ROBÔ ============
select cron.unschedule(jobid) from cron.job where jobname = 'robo-ronda';
select cron.schedule('robo-ronda', '*/10 * * * *', 'select public.robo_ronda()');
