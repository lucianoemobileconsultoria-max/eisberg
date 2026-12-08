-- =====================================================================
-- EISBERG - Controle de Pagamento por Item (PAGO: Sim / Não)
--
-- COMO USAR (uma única vez):
--   Supabase > SQL Editor > New query > cole TODO este arquivo > Run.
--   Link do projeto:
--   https://supabase.com/dashboard/project/wibqizlxrwiovgkynprj/sql/66105b49-93b9-49c8-b59e-af92eb40377a
--
-- É seguro rodar mais de uma vez. NÃO apaga nem sobrescreve dados existentes.
-- =====================================================================

alter table public.pedidos add column if not exists pago boolean not null default false;
alter table public.pedido_itens add column if not exists pago boolean not null default false;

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

notify pgrst, 'reload schema';
