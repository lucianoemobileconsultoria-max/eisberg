-- =====================================================================
-- EISBERG - Banco de dados (Supabase / PostgreSQL)
--
-- LINK DIRETO DO SQL EDITOR DESTE PROJETO NO SUPABASE:
-- https://supabase.com/dashboard/project/wibqizlxrwiovgkynprj/sql/66105b49-93b9-49c8-b59e-af92eb40377a
--
-- ATUALIZAÇÃO: opção de permitir ou não quantidade 1/2 (meia) por produto:
--   alter table public.produtos add column if not exists permite_meia boolean not null default true;
--   update public.produtos set permite_meia = false where lower(nome) like '%gelo%';
--
-- ATUALIZAÇÃO ANTERIOR: suporte a quantidade fracionada 0.5 (1/2):
--   alter table public.pedido_itens alter column quantidade type numeric(10,2);
--   alter table public.pedido_itens drop constraint if exists pedido_itens_quantidade_check;
--   alter table public.pedido_itens add constraint pedido_itens_quantidade_check check (quantidade > 0 and quantidade <= 9999);
--
-- COMO USAR: Supabase > SQL Editor > New query > cole TODO este arquivo > Run.
-- É seguro rodar mais de uma vez (não duplica tabelas nem o cardápio).
--
-- SEGURANÇA (resumo):
--   * Clientes (anônimos) só LEEM o cardápio ativo e CRIAM pedidos pela
--     função criar_pedido(), que valida tudo e usa o preço do banco.
--   * Só administradores (e-mail na tabela "admins" + login no Supabase Auth)
--     leem pedidos e alteram cardápio/pedidos.
--   * NINGUÉM exclui direto pela API: toda exclusão passa por funções que
--     exigem ser admin E a senha de exclusão (tabela app_config).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) Tabelas
-- ---------------------------------------------------------------------
create table if not exists public.categorias (
  id      bigint generated always as identity primary key,
  nome    text     not null check (length(trim(nome)) > 0),
  unidade text     not null default '',
  ordem   integer  not null default 0,
  coluna  smallint not null default 1 check (coluna in (1, 2)),
  ativo   boolean  not null default true
);

create table if not exists public.produtos (
  id           bigint generated always as identity primary key,
  categoria_id bigint        not null references public.categorias(id) on delete cascade,
  nome         text          not null check (length(trim(nome)) > 0),
  preco        numeric(10,2) not null default 0 check (preco >= 0),
  ordem        integer       not null default 0,
  ativo        boolean       not null default true,
  permite_meia boolean       not null default true
);
alter table public.produtos add column if not exists permite_meia boolean not null default true;
create index if not exists produtos_categoria_idx on public.produtos (categoria_id);

create table if not exists public.pedidos (
  id          bigint generated always as identity primary key,
  cliente     text not null,
  endereco    text not null default '',
  cidade      text not null default '',
  cod         text not null default '',
  data        text not null default '',
  observacoes text not null default '',
  status      text not null default 'novo'
              check (status in ('novo', 'em_producao', 'entregue', 'cancelado')),
  pago        boolean not null default false,
  criado_em   timestamptz not null default now()
);
alter table public.pedidos add column if not exists pago boolean not null default false;
create index if not exists pedidos_status_idx on public.pedidos (status);

-- Cada item guarda uma cópia do nome/preço da época do pedido.
create table if not exists public.pedido_itens (
  id         bigint generated always as identity primary key,
  pedido_id  bigint        not null references public.pedidos(id) on delete cascade,
  produto_id bigint        references public.produtos(id) on delete set null,
  categoria  text          not null,
  produto    text          not null,
  unidade    text          not null default '',
  quantidade numeric(10,2) not null check (quantidade > 0 and quantidade <= 9999),
  preco      numeric(10,2) not null default 0,
  pago       boolean       not null default false
);
alter table public.pedido_itens add column if not exists pago boolean not null default false;
-- Migração caso a coluna já tenha sido criada como integer anteriormente:
alter table public.pedido_itens alter column quantidade type numeric(10,2);
alter table public.pedido_itens drop constraint if exists pedido_itens_quantidade_check;
alter table public.pedido_itens add constraint pedido_itens_quantidade_check check (quantidade > 0 and quantidade <= 9999);
create index if not exists pedido_itens_pedido_idx on public.pedido_itens (pedido_id);

-- E-mails com permissão de administrador (precisam existir em Authentication > Users).
create table if not exists public.admins (
  email text primary key
);
insert into public.admins (email)
values ('admin@admin.com')
on conflict (email) do nothing;

-- Configurações internas (nunca expostas pela API).
create table if not exists public.app_config (
  chave text primary key,
  valor text not null
);
insert into public.app_config (chave, valor)
values 
  ('senha_exclusao', '789512'),
  ('nome_empresa', 'EISBERG'),
  ('telefone_empresa', '(51) 98177.7079'),
  ('whatsapp_empresa', '5551981777079')
on conflict (chave) do nothing;

-- ---------------------------------------------------------------------
-- 2) Funções auxiliares
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select (
    auth.role() = 'authenticated'
    and (
      not exists (select 1 from public.admins)
      or exists (
        select 1 from public.admins a
         where lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
      )
    )
  );
$$;

-- Pedido completo (com itens e total) em JSON.
create or replace function public._pedido_json(p_id bigint)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select to_jsonb(p) || jsonb_build_object(
           'itens', coalesce((select jsonb_agg(to_jsonb(i) order by i.id)
                                from public.pedido_itens i where i.pedido_id = p.id), '[]'::jsonb),
           'total', coalesce((select sum(i.quantidade * i.preco)
                                from public.pedido_itens i where i.pedido_id = p.id), 0))
    from public.pedidos p
   where p.id = p_id;
$$;

-- Cria (p_id nulo) ou atualiza um pedido, substituindo os itens.
-- p_cliente_final = true  => pedido vindo do app: status 'novo', só produtos
--                            ativos e COM preço; preço sempre lido do banco.
create or replace function public._gravar_pedido(p_id bigint, p_dados jsonb, p_cliente_final boolean)
returns bigint
language plpgsql security definer
set search_path = public
as $$
declare
  v_id       bigint := p_id;
  v_cliente  text   := left(trim(coalesce(p_dados ->> 'cliente', '')), 120);
  v_endereco text   := left(trim(coalesce(p_dados ->> 'endereco', '')), 200);
  v_cidade   text   := left(trim(coalesce(p_dados ->> 'cidade', '')), 80);
  v_status   text   := coalesce(p_dados ->> 'status', 'novo');
  v_item     jsonb;
  v_prod     record;
  v_qtd      numeric(10,2);
  v_pago     boolean;
  v_n        integer := 0;
  v_pagos    integer := 0;
begin
  if v_cliente = '' then
    raise exception 'Por favor, preencha o campo Cliente';
  end if;
  if p_cliente_final and v_endereco = '' then
    raise exception 'Por favor, preencha o campo Endereço';
  end if;
  if p_cliente_final and v_cidade = '' then
    raise exception 'Por favor, preencha o campo Cidade';
  end if;
  if jsonb_typeof(p_dados -> 'itens') is distinct from 'array' then
    raise exception 'Itens inválidos';
  end if;
  if p_cliente_final or v_status not in ('novo', 'em_producao', 'entregue', 'cancelado') then
    v_status := 'novo';
  end if;

  if v_id is null then
    insert into public.pedidos (cliente, endereco, cidade, cod, data, observacoes, status)
    values (v_cliente,
            v_endereco,
            v_cidade,
            '',
            left(trim(coalesce(p_dados ->> 'data', '')), 20),
            left(trim(coalesce(p_dados ->> 'observacoes', '')), 2000),
            v_status)
    returning id into v_id;

    update public.pedidos set cod = v_id::text where id = v_id;
  else
    update public.pedidos
       set cliente     = v_cliente,
           endereco    = v_endereco,
           cidade      = v_cidade,
           cod         = left(trim(coalesce(p_dados ->> 'cod', '')), 30),
           data        = left(trim(coalesce(p_dados ->> 'data', '')), 20),
           observacoes = left(trim(coalesce(p_dados ->> 'observacoes', '')), 2000),
           status      = v_status
     where id = v_id;
    if not found then
      raise exception 'Pedido não encontrado';
    end if;
    delete from public.pedido_itens where pedido_id = v_id;
  end if;

  for v_item in select * from jsonb_array_elements(p_dados -> 'itens') loop
    v_qtd := round(coalesce(nullif(v_item ->> 'quantidade', '')::numeric, 0), 2);
    continue when v_qtd <= 0;
    if v_qtd > 9999 then
      raise exception 'Quantidade inválida';
    end if;

    v_pago := (not p_cliente_final) and coalesce(
      case
        when jsonb_typeof(v_item -> 'pago') = 'boolean' then (v_item ->> 'pago')::boolean
        when lower(coalesce(v_item ->> 'pago', '')) in ('true', 't', '1', 'sim') then true
        else false
      end,
      false
    );

    select p.id, p.nome, p.preco, p.ativo, p.permite_meia, c.nome as categoria, c.unidade
      into v_prod
      from public.produtos p
      join public.categorias c on c.id = p.categoria_id
     where p.id = (v_item ->> 'produto_id')::bigint;
    if not found then
      raise exception 'Produto inexistente';
    end if;
    if p_cliente_final and (not v_prod.ativo or v_prod.preco <= 0) then
      raise exception '"%" está indisponível (sem preço)', v_prod.nome;
    end if;
    if p_cliente_final and v_qtd = 0.5 and not coalesce(v_prod.permite_meia, true) then
      raise exception '"%" aceita apenas quantidades inteiras (1/2 não permitido)', v_prod.nome;
    end if;

    insert into public.pedido_itens (pedido_id, produto_id, categoria, produto, unidade, quantidade, preco, pago)
    values (v_id, v_prod.id, v_prod.categoria, v_prod.nome, v_prod.unidade, v_qtd, v_prod.preco, v_pago);
    v_n := v_n + 1;
    if v_pago then
      v_pagos := v_pagos + 1;
    end if;
  end loop;

  if v_n = 0 then
    raise exception 'Adicione ao menos um item ao pedido';
  end if;

  update public.pedidos set pago = (v_n > 0 and v_pagos = v_n) where id = v_id;
  return v_id;
end;
$$;

-- Confere admin + senha de exclusão (com atraso para dificultar tentativas).
create or replace function public._checar_exclusao(p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;
  if coalesce(p_senha, '') <> coalesce((select valor from public.app_config where chave = 'senha_exclusao'), '') then
    perform pg_sleep(1);
    raise exception 'Senha de exclusão incorreta';
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 3) Funções públicas (RPC)
-- ---------------------------------------------------------------------
-- App do cliente: ENVIAR PEDIDO
create or replace function public.proximo_codigo()
returns bigint
language sql stable security definer
set search_path = public
as $$
  select coalesce(max(id), 0) + 1 from public.pedidos;
$$;

create or replace function public.criar_pedido(p_dados jsonb)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_id bigint;
begin
  v_id := public._gravar_pedido(null, p_dados, true);
  return public._pedido_json(v_id);
end;
$$;

-- Admin: criar (p_id nulo) ou editar pedido
create or replace function public.admin_salvar_pedido(p_id bigint, p_dados jsonb)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;
  v_id := public._gravar_pedido(p_id, p_dados, false);
  return public._pedido_json(v_id);
end;
$$;

-- Admin: exclusões (exigem senha de exclusão)
create or replace function public.excluir_pedido(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._checar_exclusao(p_senha);
  delete from public.pedidos where id = p_id;
  if not found then raise exception 'Pedido não encontrado'; end if;
end;
$$;

create or replace function public.excluir_produto(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._checar_exclusao(p_senha);
  delete from public.produtos where id = p_id;
  if not found then raise exception 'Produto não encontrado'; end if;
end;
$$;

create or replace function public.excluir_categoria(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._checar_exclusao(p_senha);
  delete from public.categorias where id = p_id;
  if not found then raise exception 'Categoria não encontrada'; end if;
end;
$$;

-- Configurações da Empresa (Nome, Telefone exibido e WhatsApp dos pedidos)
create or replace function public.obter_config()
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'nome_empresa', coalesce((select valor from public.app_config where chave = 'nome_empresa'), 'EISBERG'),
    'telefone_empresa', coalesce((select valor from public.app_config where chave = 'telefone_empresa'), '(51) 98177.7079'),
    'whatsapp_empresa', coalesce((select valor from public.app_config where chave = 'whatsapp_empresa'), '5551981777079')
  );
$$;

create or replace function public.salvar_config(p_nome text, p_telefone text, p_whatsapp text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_wa text;
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;

  v_wa := regexp_replace(coalesce(p_whatsapp, p_telefone, ''), '\D', '', 'g');
  if v_wa <> '' and length(v_wa) in (10, 11) and not v_wa ~ '^55' then
    v_wa := '55' || v_wa;
  end if;

  insert into public.app_config (chave, valor) values ('nome_empresa', coalesce(nullif(trim(p_nome), ''), 'EISBERG'))
    on conflict (chave) do update set valor = excluded.valor;

  insert into public.app_config (chave, valor) values ('telefone_empresa', coalesce(nullif(trim(p_telefone), ''), '(51) 98177.7079'))
    on conflict (chave) do update set valor = excluded.valor;

  insert into public.app_config (chave, valor) values ('whatsapp_empresa', coalesce(nullif(trim(v_wa), ''), '5551981777079'))
    on conflict (chave) do update set valor = excluded.valor;

  return public.obter_config();
end;
$$;

-- ---------------------------------------------------------------------
-- 4) Row Level Security
-- ---------------------------------------------------------------------
alter table public.categorias    enable row level security;
alter table public.produtos      enable row level security;
alter table public.pedidos       enable row level security;
alter table public.pedido_itens  enable row level security;
alter table public.admins        enable row level security;
alter table public.app_config    enable row level security;

drop policy if exists categorias_select on public.categorias;
drop policy if exists categorias_insert on public.categorias;
drop policy if exists categorias_update on public.categorias;
create policy categorias_select on public.categorias for select using (ativo or public.is_admin());
create policy categorias_insert on public.categorias for insert with check (public.is_admin());
create policy categorias_update on public.categorias for update using (public.is_admin()) with check (public.is_admin());

drop policy if exists produtos_select on public.produtos;
drop policy if exists produtos_insert on public.produtos;
drop policy if exists produtos_update on public.produtos;
create policy produtos_select on public.produtos for select using (ativo or public.is_admin());
create policy produtos_insert on public.produtos for insert with check (public.is_admin());
create policy produtos_update on public.produtos for update using (public.is_admin()) with check (public.is_admin());

drop policy if exists pedidos_select on public.pedidos;
drop policy if exists pedidos_update on public.pedidos;
create policy pedidos_select on public.pedidos for select using (public.is_admin());
create policy pedidos_update on public.pedidos for update using (public.is_admin()) with check (public.is_admin());

drop policy if exists pedido_itens_select on public.pedido_itens;
create policy pedido_itens_select on public.pedido_itens for select using (public.is_admin());

-- admins e app_config: sem nenhuma policy = invisíveis pela API.
-- Não existe policy de DELETE em nenhuma tabela (exclusão só pelas funções).

-- ---------------------------------------------------------------------
-- 5) Permissões
-- ---------------------------------------------------------------------
grant usage on schema public to anon, authenticated;

revoke all on public.categorias, public.produtos, public.pedidos,
              public.pedido_itens, public.admins, public.app_config from anon, authenticated;

grant select on public.categorias, public.produtos to anon, authenticated;
grant insert, update on public.categorias, public.produtos to authenticated;
grant select, update on public.pedidos to authenticated;
grant select on public.pedido_itens to authenticated;

-- Funções internas: ninguém chama pela API.
revoke execute on function public._pedido_json(bigint)                    from public, anon, authenticated;
revoke execute on function public._gravar_pedido(bigint, jsonb, boolean)  from public, anon, authenticated;
revoke execute on function public._checar_exclusao(text)                  from public, anon, authenticated;

-- Funções públicas
revoke execute on function public.proximo_codigo()                 from public;
revoke execute on function public.criar_pedido(jsonb)              from public;
revoke execute on function public.admin_salvar_pedido(bigint, jsonb) from public;
revoke execute on function public.excluir_pedido(bigint, text)     from public;
revoke execute on function public.excluir_produto(bigint, text)    from public;
revoke execute on function public.excluir_categoria(bigint, text)  from public;
revoke execute on function public.obter_config()                   from public;
revoke execute on function public.salvar_config(text, text, text)  from public;
grant  execute on function public.is_admin()                       to anon, authenticated;
grant  execute on function public.proximo_codigo()                 to anon, authenticated;
grant  execute on function public.obter_config()                   to anon, authenticated;
grant  execute on function public.criar_pedido(jsonb)              to anon, authenticated;
grant  execute on function public.salvar_config(text, text, text)  to authenticated;
grant  execute on function public.admin_salvar_pedido(bigint, jsonb) to authenticated;
grant  execute on function public.excluir_pedido(bigint, text)     to authenticated;
grant  execute on function public.excluir_produto(bigint, text)    to authenticated;
grant  execute on function public.excluir_categoria(bigint, text)  to authenticated;

-- ---------------------------------------------------------------------
-- 6) Cardápio inicial (idêntico ao formulário de referência)
--    Só carrega se a tabela de categorias estiver vazia.
-- ---------------------------------------------------------------------
do $$
declare
  v_cat   jsonb;
  v_prod  jsonb;
  v_cid   bigint;
  v_i     integer := 0;
  v_j     integer;
  v_cardapio jsonb := $json$[
    {"nome":"POTES 2 LITROS","unidade":"UND","coluna":1,"produtos":[["Cassata",1],["Napolitano",2],["Abacaxi Francês",3.5],["Casadinho",1],["Banana Split",5],["Creme",7]]},
    {"nome":"CLÁSSICOS","unidade":"UND","coluna":1,"produtos":[["Prime Black",0],["Prime White",0],["Prime Trufa",0],["Skimo c/ 20",0],["Brigadeiro c/ 20",0],["Superkito c/ 20",0],["Sonho de Bombom c/ 20",0],["Super Barrita c/ 24",0]]},
    {"nome":"SUNDAE C/ 6 - 80g","unidade":"CX.","coluna":1,"produtos":[["Napolitano",0]]},
    {"nome":"COPÃO C/ 12","unidade":"","coluna":1,"produtos":[["Chyky 100g",0]]},
    {"nome":"PICOLÉ C/ 30","unidade":"CX.","coluna":2,"produtos":[["Abacaxi",0],["Limão",0],["Uva",0]]},
    {"nome":"PICOLÉ C/ 30","unidade":"CX.","coluna":2,"produtos":[["Coco",0],["Chocolate",0],["Leite Condensado",0],["Morango",0]]},
    {"nome":"DIVERSOS","unidade":"","coluna":2,"produtos":[["Cartaz",0],["Tabela de Preços",0],["Gelo 3Kg",0]]},
    {"nome":"AÇAÍ 160g C/ 8","unidade":"","coluna":2,"produtos":[["Banana",0],["Morango",0]]},
    {"nome":"POP ICE","unidade":"","coluna":2,"produtos":[["Morango",0],["Creme",0],["Chocolate",0]]}
  ]$json$;
begin
  if exists (select 1 from public.categorias) then
    return;
  end if;
  for v_cat in select * from jsonb_array_elements(v_cardapio) loop
    v_i := v_i + 1;
    insert into public.categorias (nome, unidade, coluna, ordem)
    values (v_cat ->> 'nome', v_cat ->> 'unidade', (v_cat ->> 'coluna')::smallint, v_i)
    returning id into v_cid;
    v_j := 0;
    for v_prod in select * from jsonb_array_elements(v_cat -> 'produtos') loop
      v_j := v_j + 1;
      insert into public.produtos (categoria_id, nome, preco, ordem)
      values (v_cid, v_prod ->> 0, (v_prod ->> 1)::numeric, v_j);
    end loop;
  end loop;
end $$;

-- =====================================================================
-- PRÓXIMO PASSO (uma vez só): cadastre o administrador
--   1. Supabase > Authentication > Users > Add user (e-mail + senha, marque
--      "Auto Confirm User").
--   2. Rode no SQL Editor, trocando pelo SEU e-mail:
--
--        insert into public.admins (email) values ('seu@email.com');
--
-- Para trocar a senha de exclusão:
--        update public.app_config set valor = 'NOVA_SENHA' where chave = 'senha_exclusao';
-- =====================================================================

-- ---------------------------------------------------------------------
-- 7) Despesas / Gastos (aba "Despesas" do painel admin)
-- ---------------------------------------------------------------------
create table if not exists public.despesas (
  id               bigint generated always as identity primary key,
  data             date          not null default current_date,
  descricao        text          not null check (char_length(btrim(descricao)) between 1 and 200),
  valor            numeric(12,2) not null check (valor >= 0),
  forma_pagamento  text          not null default 'dinheiro'
                                 check (forma_pagamento in ('dinheiro', 'pix', 'cartao')),
  data_pagamento   date,                       -- só para cartão
  parcelas         integer       not null default 1 check (parcelas between 1 and 48),
  criado_em        timestamptz   not null default now()
);
create index if not exists despesas_data_idx on public.despesas (data desc, id desc);

alter table public.despesas enable row level security;

drop policy if exists despesas_select on public.despesas;
drop policy if exists despesas_insert on public.despesas;
drop policy if exists despesas_update on public.despesas;
create policy despesas_select on public.despesas for select using (public.is_admin());
create policy despesas_insert on public.despesas for insert with check (public.is_admin());
create policy despesas_update on public.despesas for update using (public.is_admin()) with check (public.is_admin());
-- Não existe policy de DELETE: a exclusão só ocorre pela função abaixo (exige a senha de exclusão).

create or replace function public.excluir_despesa(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._checar_exclusao(p_senha);
  delete from public.despesas where id = p_id;
  if not found then raise exception 'Despesa não encontrada'; end if;
end;
$$;

revoke all on public.despesas from anon, authenticated;
grant select, insert, update on public.despesas to authenticated;
revoke execute on function public.excluir_despesa(bigint, text) from public;
grant  execute on function public.excluir_despesa(bigint, text) to authenticated;

-- ---------------------------------------------------------------------
-- 8) Usuários do App (aba "Usuários" do painel admin)
-- ---------------------------------------------------------------------
create extension if not exists pgcrypto;

create table if not exists public.usuarios (
  id            bigint generated always as identity primary key,
  nome          text        not null default '' check (char_length(btrim(nome)) <= 120),
  login         text        not null check (char_length(btrim(login)) between 2 and 120 and btrim(login) !~ '\s'),
  senha_hash    text        not null,
  ativo         boolean     not null default true,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create unique index if not exists usuarios_login_lower_uidx on public.usuarios (lower(btrim(login)));
create index if not exists usuarios_ativo_idx on public.usuarios (ativo, id desc);

alter table public.usuarios enable row level security;
revoke all on public.usuarios from anon, authenticated;

create or replace function public.admin_listar_usuarios()
returns table (
  id            bigint,
  nome          text,
  login         text,
  ativo         boolean,
  criado_em     timestamptz,
  atualizado_em timestamptz
)
language plpgsql stable security definer
set search_path = public, extensions
as $$
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;
  return query
    select u.id, u.nome, u.login, u.ativo, u.criado_em, u.atualizado_em
      from public.usuarios u
     order by u.id desc;
end;
$$;

create or replace function public.admin_salvar_usuario(
  p_id    bigint,
  p_nome  text,
  p_login text,
  p_senha text,
  p_ativo boolean default true
)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_nome  text := btrim(coalesce(p_nome, ''));
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_senha text := coalesce(p_senha, '');
  v_ativo boolean := coalesce(p_ativo, true);
  v_row   public.usuarios%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;
  if char_length(v_nome) > 120 then
    raise exception 'O nome deve ter no máximo 120 caracteres';
  end if;
  if char_length(v_login) < 2 or char_length(v_login) > 120 or v_login ~ '\s' then
    raise exception 'Informe um login válido (mínimo 2 caracteres, sem espaços)';
  end if;
  if exists (
    select 1 from public.usuarios
     where lower(btrim(login)) = v_login
       and (p_id is null or id <> p_id)
  ) then
    raise exception 'Já existe um usuário cadastrado com este login';
  end if;

  if p_id is null then
    if char_length(v_senha) < 4 then
      raise exception 'Informe uma senha com pelo menos 4 caracteres';
    end if;
    insert into public.usuarios (nome, login, senha_hash, ativo)
    values (v_nome, v_login, crypt(v_senha, gen_salt('bf')), v_ativo)
    returning * into v_row;
  else
    if char_length(v_senha) > 0 then
      if char_length(v_senha) < 4 then
        raise exception 'A nova senha deve ter pelo menos 4 caracteres';
      end if;
      update public.usuarios
         set nome = v_nome,
             login = v_login,
             senha_hash = crypt(v_senha, gen_salt('bf')),
             ativo = v_ativo,
             atualizado_em = now()
       where id = p_id
      returning * into v_row;
    else
      update public.usuarios
         set nome = v_nome,
             login = v_login,
             ativo = v_ativo,
             atualizado_em = now()
       where id = p_id
      returning * into v_row;
    end if;
    if v_row.id is null then
      raise exception 'Usuário não encontrado';
    end if;
  end if;

  return jsonb_build_object(
    'id', v_row.id,
    'nome', v_row.nome,
    'login', v_row.login,
    'ativo', v_row.ativo,
    'criado_em', v_row.criado_em,
    'atualizado_em', v_row.atualizado_em
  );
end;
$$;

create or replace function public.excluir_usuario(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._checar_exclusao(p_senha);
  delete from public.usuarios where id = p_id;
  if not found then
    raise exception 'Usuário não encontrado';
  end if;
end;
$$;

create or replace function public.login_usuario(p_login text, p_senha text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_row   public.usuarios%rowtype;
begin
  if v_login = '' or coalesce(p_senha, '') = '' then
    raise exception 'Informe seu login e sua senha';
  end if;

  select * into v_row
    from public.usuarios
   where lower(btrim(login)) = v_login
      or (position('@' in v_login) = 0 and lower(btrim(login)) = v_login || '@eisberg.com')
   limit 1;

  if v_row.id is null or v_row.senha_hash <> crypt(p_senha, v_row.senha_hash) then
    perform pg_sleep(0.5);
    raise exception 'Login ou senha incorretos';
  end if;

  if not v_row.ativo then
    raise exception 'Usuário desativado. Contate o administrador.';
  end if;

  return jsonb_build_object(
    'id', v_row.id,
    'nome', v_row.nome,
    'login', v_row.login,
    'ativo', v_row.ativo
  );
end;
$$;

create or replace function public.validar_usuario_ativo(p_id bigint, p_login text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.usuarios
     where id = p_id
       and lower(btrim(login)) = lower(btrim(coalesce(p_login, '')))
       and ativo = true
  );
$$;

revoke execute on function public.admin_listar_usuarios() from public;
revoke execute on function public.admin_salvar_usuario(bigint, text, text, text, boolean) from public;
revoke execute on function public.excluir_usuario(bigint, text) from public;
revoke execute on function public.login_usuario(text, text) from public;
revoke execute on function public.validar_usuario_ativo(bigint, text) from public;

grant execute on function public.admin_listar_usuarios() to authenticated;
grant execute on function public.admin_salvar_usuario(bigint, text, text, text, boolean) to authenticated;
grant execute on function public.excluir_usuario(bigint, text) to authenticated;
grant execute on function public.login_usuario(text, text) to anon, authenticated;
grant execute on function public.validar_usuario_ativo(bigint, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 9) Controle de Estoque (entradas com NF + baixa automática em pedidos concluídos)
-- ---------------------------------------------------------------------
alter table public.produtos add column if not exists estoque numeric(10,2) not null default 0;

create table if not exists public.estoque_movimentos (
  id          bigint generated always as identity primary key,
  produto_id  bigint        not null references public.produtos(id) on delete cascade,
  tipo        text          not null check (tipo in ('entrada', 'saida_manual', 'saida_pedido')),
  quantidade  numeric(10,2) not null check (quantidade > 0 and quantidade <= 999999),
  data        date          not null default current_date,
  numero_nf   text          not null default '' check (char_length(btrim(numero_nf)) <= 60),
  pedido_id   bigint        references public.pedidos(id) on delete cascade,
  observacao  text          not null default '' check (char_length(btrim(observacao)) <= 300),
  criado_em   timestamptz   not null default now()
);
create index if not exists estoque_mov_produto_idx on public.estoque_movimentos (produto_id, data desc, id desc);
create index if not exists estoque_mov_pedido_idx  on public.estoque_movimentos (pedido_id) where pedido_id is not null;
create index if not exists estoque_mov_data_idx    on public.estoque_movimentos (data desc, id desc);

alter table public.estoque_movimentos enable row level security;
drop policy if exists estoque_mov_select on public.estoque_movimentos;
create policy estoque_mov_select on public.estoque_movimentos
  for select to authenticated using (public.is_admin());

revoke all on public.estoque_movimentos from anon, authenticated;
grant select on public.estoque_movimentos to authenticated;

create or replace function public._estoque_movimentos_atualizar_saldo()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_delta_old numeric(10,2);
  v_delta_new numeric(10,2);
begin
  if tg_op = 'INSERT' then
    v_delta_new := case when new.tipo = 'entrada' then new.quantidade else -new.quantidade end;
    update public.produtos set estoque = estoque + v_delta_new where id = new.produto_id;
    return new;
  elsif tg_op = 'DELETE' then
    v_delta_old := case when old.tipo = 'entrada' then old.quantidade else -old.quantidade end;
    update public.produtos set estoque = estoque - v_delta_old where id = old.produto_id;
    return old;
  elsif tg_op = 'UPDATE' then
    v_delta_old := case when old.tipo = 'entrada' then old.quantidade else -old.quantidade end;
    v_delta_new := case when new.tipo = 'entrada' then new.quantidade else -new.quantidade end;
    if old.produto_id = new.produto_id then
      update public.produtos set estoque = estoque + (v_delta_new - v_delta_old) where id = new.produto_id;
    else
      update public.produtos set estoque = estoque - v_delta_old where id = old.produto_id;
      update public.produtos set estoque = estoque + v_delta_new where id = new.produto_id;
    end if;
    return new;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_estoque_movimentos_saldo on public.estoque_movimentos;
create trigger trg_estoque_movimentos_saldo
  after insert or update or delete on public.estoque_movimentos
  for each row execute function public._estoque_movimentos_atualizar_saldo();

create or replace function public._sincronizar_estoque_pedido(p_pedido_id bigint)
returns void
language plpgsql security definer
set search_path = public
as $$
declare
  v_status  text;
  v_cliente text;
begin
  if p_pedido_id is null then return; end if;

  delete from public.estoque_movimentos
   where pedido_id = p_pedido_id
     and tipo = 'saida_pedido';

  select status, cliente into v_status, v_cliente
    from public.pedidos
   where id = p_pedido_id;

  if v_status = 'entregue' then
    insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, numero_nf, pedido_id, observacao)
    select pi.produto_id,
           'saida_pedido',
           pi.quantidade,
           current_date,
           '',
           p_pedido_id,
           'Baixa automática - Pedido #' || p_pedido_id ||
             case when btrim(coalesce(v_cliente, '')) <> '' then ' (' || left(btrim(v_cliente), 120) || ')' else '' end
      from public.pedido_itens pi
     where pi.pedido_id = p_pedido_id
       and pi.produto_id is not null
       and pi.quantidade > 0;
  end if;
end;
$$;

create or replace function public._trg_pedidos_estoque()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  perform public._sincronizar_estoque_pedido(new.id);
  return new;
end;
$$;

drop trigger if exists trg_pedidos_estoque on public.pedidos;
create trigger trg_pedidos_estoque
  after update of status on public.pedidos
  for each row
  when (old.status is distinct from new.status)
  execute function public._trg_pedidos_estoque();

create or replace function public._trg_pedidos_estoque_del()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  delete from public.estoque_movimentos
   where pedido_id = old.id
     and tipo = 'saida_pedido';
  return old;
end;
$$;

drop trigger if exists trg_pedidos_estoque_del on public.pedidos;
create trigger trg_pedidos_estoque_del
  before delete on public.pedidos
  for each row execute function public._trg_pedidos_estoque_del();

create or replace function public._trg_pedido_itens_estoque()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_pid    bigint;
  v_status text;
begin
  v_pid := case when tg_op = 'DELETE' then old.pedido_id else new.pedido_id end;
  select status into v_status from public.pedidos where id = v_pid;
  if v_status = 'entregue' then
    perform public._sincronizar_estoque_pedido(v_pid);
  end if;
  return null;
end;
$$;

drop trigger if exists trg_pedido_itens_estoque on public.pedido_itens;
create trigger trg_pedido_itens_estoque
  after insert or update or delete on public.pedido_itens
  for each row execute function public._trg_pedido_itens_estoque();

create or replace function public.admin_registrar_movimento_estoque(
  p_produto_id bigint,
  p_tipo       text,
  p_quantidade numeric,
  p_data       date default current_date,
  p_numero_nf  text default '',
  p_observacao text default ''
)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_tipo text := lower(btrim(coalesce(p_tipo, 'entrada')));
  v_qtd  numeric(10,2) := round(coalesce(p_quantidade, 0), 2);
  v_data date := coalesce(p_data, current_date);
  v_nf   text := left(btrim(coalesce(p_numero_nf, '')), 60);
  v_obs  text := left(btrim(coalesce(p_observacao, '')), 300);
  v_mov  public.estoque_movimentos%rowtype;
  v_est  numeric(10,2);
begin
  if not public.is_admin() then
    raise exception 'Acesso negado';
  end if;
  if v_tipo not in ('entrada', 'saida_manual') then
    raise exception 'Tipo de movimentação inválido';
  end if;
  if v_qtd <= 0 or v_qtd > 999999 then
    raise exception 'Informe uma quantidade maior que zero';
  end if;
  if not exists (select 1 from public.produtos where id = p_produto_id) then
    raise exception 'Produto não encontrado';
  end if;

  insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, numero_nf, observacao)
  values (p_produto_id, v_tipo, v_qtd, v_data, v_nf, v_obs)
  returning * into v_mov;

  select estoque into v_est from public.produtos where id = p_produto_id;

  return jsonb_build_object(
    'id', v_mov.id,
    'produto_id', v_mov.produto_id,
    'tipo', v_mov.tipo,
    'quantidade', v_mov.quantidade,
    'data', v_mov.data,
    'numero_nf', v_mov.numero_nf,
    'observacao', v_mov.observacao,
    'criado_em', v_mov.criado_em,
    'estoque_atual', v_est
  );
end;
$$;

create or replace function public.excluir_movimento_estoque(p_id bigint, p_senha text)
returns void
language plpgsql security definer
set search_path = public
as $$
declare
  v_tipo text;
begin
  perform public._checar_exclusao(p_senha);
  select tipo into v_tipo from public.estoque_movimentos where id = p_id;
  if not found then
    raise exception 'Movimentação não encontrada';
  end if;
  if v_tipo = 'saida_pedido' then
    raise exception 'Esta baixa está vinculada a um pedido concluído. Para estornar, altere o status do pedido.';
  end if;
  delete from public.estoque_movimentos where id = p_id;
end;
$$;

revoke execute on function public._estoque_movimentos_atualizar_saldo() from public, anon, authenticated;
revoke execute on function public._sincronizar_estoque_pedido(bigint)   from public, anon, authenticated;
revoke execute on function public._trg_pedidos_estoque()                from public, anon, authenticated;
revoke execute on function public._trg_pedidos_estoque_del()            from public, anon, authenticated;
revoke execute on function public._trg_pedido_itens_estoque()           from public, anon, authenticated;

revoke execute on function public.admin_registrar_movimento_estoque(bigint, text, numeric, date, text, text) from public;
revoke execute on function public.excluir_movimento_estoque(bigint, text) from public;
grant  execute on function public.admin_registrar_movimento_estoque(bigint, text, numeric, date, text, text) to authenticated;
grant  execute on function public.excluir_movimento_estoque(bigint, text) to authenticated;
