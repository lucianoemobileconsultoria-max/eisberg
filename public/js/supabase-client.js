/**
 * EISBERG - Cliente do Supabase (sem dependências externas)
 *
 * Usa a REST API do PostgREST + GoTrue nativamente via fetch.
 * Compatível tanto com Node.js (>=18) quanto direto no navegador.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.eisbergSupabase = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  const DEFAULT_CONFIG = {
    url: 'https://wibqizlxrwiovgkynprj.supabase.co',
    anonKey: 'sb_publishable_ayOLQ43DrKTulXIljw6YqQ_Dt_ZUeel',
    whatsapp: '5551981777079',
  };
  const COMPANY_CONFIG_STORAGE_KEY = 'eisberg_company_config';

  function readCachedCompanyConfig() {
    try {
      if (typeof localStorage !== 'undefined') {
        const raw = localStorage.getItem(COMPANY_CONFIG_STORAGE_KEY);
        if (raw) {
          const parsed = JSON.parse(raw);
          if (parsed && typeof parsed === 'object' && (parsed.telefone_empresa || parsed.whatsapp_empresa)) {
            return parsed;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  function writeCachedCompanyConfig(cfg) {
    try {
      if (typeof localStorage !== 'undefined' && cfg && typeof cfg === 'object') {
        localStorage.setItem(COMPANY_CONFIG_STORAGE_KEY, JSON.stringify(cfg));
      }
    } catch (_) {}
  }

  function createClient(options) {
    const opts = Object.assign({}, DEFAULT_CONFIG, options || {});
    const base = opts.url.replace(/\/+$/, '');
    let token = opts.token || null;

    function setToken(t) { token = t || null; }
    function getToken() { return token; }

    function headers(extra, noAuth) {
      const h = {
        'Content-Type': 'application/json',
        apikey: opts.anonKey,
      };
      if (!noAuth && token) {
        h.Authorization = 'Bearer ' + token;
      } else {
        h.Authorization = 'Bearer ' + opts.anonKey;
      }
      return Object.assign(h, extra || {});
    }

    async function req(path, init) {
      init = Object.assign({}, init || {});
      var noAuth = !!init.noAuth;
      delete init.noAuth;
      if (init.cache === undefined) init.cache = 'no-store';
      init.headers = headers(init.headers, noAuth);
      const res = await fetch(base + path, init);
      const ct = res.headers.get('content-type') || '';
      const data = ct.includes('json') ? await res.json().catch(function () { return null; }) : null;

      if (!res.ok) {
        var msg = (data && (data.message || data.error_description || data.msg || data.error)) ||
                  ('Erro HTTP ' + res.status);
        var err = new Error(msg);
        err.status = res.status;
        err.data = data;
        throw err;
      }
      return data;
    }

    // --- Auth (GoTrue) ---
    var auth = {
      signInWithPassword: async function (email, password) {
        var data = await req('/auth/v1/token?grant_type=password', {
          method: 'POST',
          noAuth: true,
          body: JSON.stringify({ email: email, password: password }),
        });
        setToken(data.access_token);
        return data;
      },
      refreshSession: async function (refreshToken) {
        if (!refreshToken) throw new Error('Refresh token ausente');
        var data = await req('/auth/v1/token?grant_type=refresh_token', {
          method: 'POST',
          noAuth: true,
          body: JSON.stringify({ refresh_token: refreshToken }),
        });
        setToken(data.access_token);
        return data;
      },
      signOut: async function () {
        try {
          if (token) await req('/auth/v1/logout', { method: 'POST' });
        } finally {
          setToken(null);
        }
      },
      getUser: async function () {
        if (!token) return null;
        return await req('/auth/v1/user', { method: 'GET' });
      },
    };

    // --- Configurações da Empresa (público / admin) ---
    async function getConfig() {
      try {
        // Chamada pública via anonKey para nunca falhar caso o JWT de usuário tenha expirado
        var res = await req('/rest/v1/rpc/obter_config', {
          method: 'POST',
          noAuth: true,
          cache: 'no-store',
          body: '{}',
        });
        if (Array.isArray(res)) res = res[0];
        if (res && typeof res === 'object') {
          if (res.whatsapp_empresa) opts.whatsapp = res.whatsapp_empresa;
          writeCachedCompanyConfig(res);
          return res;
        }
      } catch (err) {
        if (typeof console !== 'undefined' && console.warn) {
          console.warn('Falha ao buscar configurações da empresa:', err && err.message ? err.message : err);
        }
      }
      var cached = readCachedCompanyConfig();
      if (cached) {
        if (cached.whatsapp_empresa) opts.whatsapp = cached.whatsapp_empresa;
        return cached;
      }
      return {
        nome_empresa: 'EISBERG',
        telefone_empresa: '(51) 98177.7079',
        whatsapp_empresa: opts.whatsapp || '5551981777079'
      };
    }

    async function salvarConfig(nome, telefone, whatsapp) {
      var res = await req('/rest/v1/rpc/salvar_config', {
        method: 'POST',
        cache: 'no-store',
        body: JSON.stringify({ p_nome: nome, p_telefone: telefone, p_whatsapp: whatsapp }),
      });
      if (Array.isArray(res)) res = res[0];
      if (res && typeof res === 'object') {
        if (res.whatsapp_empresa) opts.whatsapp = res.whatsapp_empresa;
        writeCachedCompanyConfig(res);
      }
      return res;
    }

    // --- Catálogo (público) ---
    async function getProximoCodigo() {
      try {
        var res = await req('/rest/v1/rpc/proximo_codigo', { method: 'POST' });
        return res != null ? String(res) : '1';
      } catch (_) {
        return '1';
      }
    }

    async function getCatalogo() {
      var cats = await req('/rest/v1/categorias?select=*&order=coluna.asc,ordem.asc,id.asc');
      var prods = await req('/rest/v1/produtos?select=*&order=ordem.asc,id.asc');
      var mapa = {};
      cats.forEach(function (c) {
        c.produtos = [];
        mapa[c.id] = c;
      });
      prods.forEach(function (p) {
        if (mapa[p.categoria_id]) mapa[p.categoria_id].produtos.push(p);
      });
      return cats;
    }

    // --- Pedidos ---
    async function criarPedido(dados) {
      return await req('/rest/v1/rpc/criar_pedido', {
        method: 'POST',
        body: JSON.stringify({ p_dados: dados }),
      });
    }

    async function adminSalvarPedido(id, dados) {
      return await req('/rest/v1/rpc/admin_salvar_pedido', {
        method: 'POST',
        body: JSON.stringify({ p_id: id || null, p_dados: dados }),
      });
    }

    async function adminListarPedidos(filtro) {
      filtro = filtro || {};
      var filtros = [];
      if (filtro.status) filtros.push('status=eq.' + encodeURIComponent(filtro.status));
      if (filtro.q) {
        var q = filtro.q;
        var or = 'cliente.ilike.*' + encodeURIComponent(q) + '*' +
                 ',cidade.ilike.*' + encodeURIComponent(q) + '*' +
                 ',cod.ilike.*' + encodeURIComponent(q) + '*';
        if (!isNaN(Number(q))) or += ',id.eq.' + Number(q);
        filtros.push('or=(' + or + ')');
      }
      var montarQs = function (comPago) {
        var sel = comPago
          ? 'select=*,pedido_itens(produto_id,produto,categoria,quantidade,preco,pago)'
          : 'select=*,pedido_itens(produto_id,produto,categoria,quantidade,preco)';
        return [sel, 'order=id.desc', 'limit=500'].concat(filtros).join('&');
      };

      var rows;
      try {
        rows = await req('/rest/v1/pedidos?' + montarQs(true));
      } catch (err) {
        if (err && /pago/i.test(err.message || '')) {
          rows = await req('/rest/v1/pedidos?' + montarQs(false));
        } else {
          throw err;
        }
      }

      // Resumo de contagem por status (feito em uma passada)
      var resumo = { novo: 0, em_producao: 0, entregue: 0, cancelado: 0 };
      if (filtro.resumo !== false) {
        var resumoRows = await req('/rest/v1/pedidos?select=status');
        (resumoRows || []).forEach(function (r) {
          if (resumo[r.status] !== undefined) resumo[r.status]++;
        });
      }

      rows.forEach(function (p) {
        var itens = p.pedido_itens || [];
        p.total_itens = itens.reduce(function (s, i) { return s + (i.quantidade || 0); }, 0);
        p.total = itens.reduce(function (s, i) { return s + (i.quantidade || 0) * (i.preco || 0); }, 0);
      });

      return {
        pedidos: rows,
        resumo: Object.keys(resumo).map(function (k) { return { status: k, n: resumo[k] }; }),
      };
    }

    async function adminGetPedido(id) {
      var rows = await req('/rest/v1/pedidos?id=eq.' + id + '&select=*,pedido_itens(*)');
      if (!rows || !rows.length) {
        var err = new Error('Pedido não encontrado');
        err.status = 404;
        throw err;
      }
      var p = rows[0];
      p.itens = p.pedido_itens || [];
      p.itens.sort(function (a, b) { return a.id - b.id; });
      delete p.pedido_itens;
      p.total = p.itens.reduce(function (s, i) { return s + (i.quantidade || 0) * (i.preco || 0); }, 0);
      return p;
    }

    async function adminAtualizarStatus(id, status) {
      var rows = await req('/rest/v1/pedidos?id=eq.' + id, {
        method: 'PATCH',
        headers: { Prefer: 'return=representation' },
        body: JSON.stringify({ status: status }),
      });
      return rows && rows[0];
    }

    // --- CRUD Categorias ---
    async function adminCriarCategoria(c) {
      var rows = await req('/rest/v1/categorias', {
        method: 'POST',
        headers: { Prefer: 'return=representation' },
        body: JSON.stringify({
          nome: c.nome,
          unidade: c.unidade || '',
          coluna: Number(c.coluna) === 2 ? 2 : 1,
          ordem: Number(c.ordem) || 0,
          ativo: c.ativo !== false,
        }),
      });
      return rows && rows[0];
    }

    async function adminAtualizarCategoria(id, c) {
      var rows = await req('/rest/v1/categorias?id=eq.' + id, {
        method: 'PATCH',
        headers: { Prefer: 'return=representation' },
        body: JSON.stringify({
          nome: c.nome,
          unidade: c.unidade || '',
          coluna: Number(c.coluna) === 2 ? 2 : 1,
          ordem: Number(c.ordem) || 0,
          ativo: c.ativo !== false,
        }),
      });
      return rows && rows[0];
    }

    // --- CRUD Produtos ---
    async function adminListarProdutos() {
      return await req(
        '/rest/v1/produtos?select=*,categorias(nome,coluna,ordem)&order=ordem.asc,id.asc'
      ).then(function (rows) {
        return rows.map(function (p) {
          p.categoria = (p.categorias && p.categorias.nome) || '';
          return p;
        });
      });
    }

    async function adminCriarProduto(p) {
      var body = {
        categoria_id: Number(p.categoria_id),
        nome: p.nome,
        preco: Number(p.preco) || 0,
        ordem: Number(p.ordem) || 0,
        ativo: p.ativo !== false,
      };
      if (p.permite_meia !== undefined) body.permite_meia = p.permite_meia !== false;
      try {
        var rows = await req('/rest/v1/produtos', {
          method: 'POST',
          headers: { Prefer: 'return=representation' },
          body: JSON.stringify(body),
        });
        return rows && rows[0];
      } catch (err) {
        if (err && err.message && err.message.includes('permite_meia')) {
          delete body.permite_meia;
          var fallbackRows = await req('/rest/v1/produtos', {
            method: 'POST',
            headers: { Prefer: 'return=representation' },
            body: JSON.stringify(body),
          });
          var colErr = new Error('Produto criado, mas para gravar a opção 1/2 no banco execute no Supabase SQL Editor: ALTER TABLE public.produtos ADD COLUMN IF NOT EXISTS permite_meia BOOLEAN NOT NULL DEFAULT TRUE;');
          colErr.partialSuccess = true;
          throw colErr;
        }
        throw err;
      }
    }

    async function adminAtualizarProduto(id, p) {
      var body = {};
      if (p.categoria_id !== undefined) body.categoria_id = Number(p.categoria_id);
      if (p.nome !== undefined) body.nome = p.nome;
      if (p.preco !== undefined) body.preco = Number(p.preco) || 0;
      if (p.ordem !== undefined) body.ordem = Number(p.ordem) || 0;
      if (p.ativo !== undefined) body.ativo = p.ativo !== false;
      if (p.permite_meia !== undefined) body.permite_meia = p.permite_meia !== false;
      try {
        var rows = await req('/rest/v1/produtos?id=eq.' + id, {
          method: 'PATCH',
          headers: { Prefer: 'return=representation' },
          body: JSON.stringify(body),
        });
        return rows && rows[0];
      } catch (err) {
        if (err && err.message && err.message.includes('permite_meia')) {
          delete body.permite_meia;
          var fallbackRows = await req('/rest/v1/produtos?id=eq.' + id, {
            method: 'PATCH',
            headers: { Prefer: 'return=representation' },
            body: JSON.stringify(body),
          });
          var colErr = new Error('Produto atualizado, mas para gravar a opção 1/2 no banco execute no Supabase SQL Editor: ALTER TABLE public.produtos ADD COLUMN IF NOT EXISTS permite_meia BOOLEAN NOT NULL DEFAULT TRUE;');
          colErr.partialSuccess = true;
          throw colErr;
        }
        throw err;
      }
    }

    // --- Exclusões (exigem senha de exclusão) ---
    async function excluirPedido(id, senha) {
      return await req('/rest/v1/rpc/excluir_pedido', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    async function excluirProduto(id, senha) {
      return await req('/rest/v1/rpc/excluir_produto', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    async function excluirCategoria(id, senha) {
      return await req('/rest/v1/rpc/excluir_categoria', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    // --- Despesas (gastos) ---
    async function adminListarDespesas() {
      return (await req('/rest/v1/despesas?select=*&order=data.desc,id.desc&limit=5000')) || [];
    }

    async function adminSalvarDespesa(id, d) {
      var body = {
        data: d.data,
        descricao: String(d.descricao || '').trim(),
        valor: Number(d.valor) || 0,
        forma_pagamento: d.forma_pagamento,
        data_pagamento: d.forma_pagamento === 'cartao' ? (d.data_pagamento || null) : null,
        parcelas: d.forma_pagamento === 'cartao' ? (Number(d.parcelas) || 1) : 1,
      };
      if (id) {
        var rows = await req('/rest/v1/despesas?id=eq.' + id, {
          method: 'PATCH',
          headers: { Prefer: 'return=representation' },
          body: JSON.stringify(body),
        });
        return rows && rows[0];
      }
      var criado = await req('/rest/v1/despesas', {
        method: 'POST',
        headers: { Prefer: 'return=representation' },
        body: JSON.stringify(body),
      });
      return criado && criado[0];
    }

    async function excluirDespesa(id, senha) {
      return await req('/rest/v1/rpc/excluir_despesa', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    // --- Usuários do App (login e senha) ---
    async function adminListarUsuarios() {
      return (await req('/rest/v1/rpc/admin_listar_usuarios', {
        method: 'POST',
        body: '{}',
      })) || [];
    }

    async function adminSalvarUsuario(id, u) {
      return await req('/rest/v1/rpc/admin_salvar_usuario', {
        method: 'POST',
        body: JSON.stringify({
          p_id: id || null,
          p_nome: String((u && u.nome) || '').trim(),
          p_login: String((u && u.login) || '').trim(),
          p_senha: (u && u.senha) ? String(u.senha) : '',
          p_ativo: !u || u.ativo !== false,
        }),
      });
    }

    async function excluirUsuario(id, senha) {
      return await req('/rest/v1/rpc/excluir_usuario', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    async function loginUsuario(login, senha) {
      return await req('/rest/v1/rpc/login_usuario', {
        method: 'POST',
        noAuth: true,
        body: JSON.stringify({ p_login: login, p_senha: senha }),
      });
    }

    async function validarUsuarioAtivo(id, login) {
      var res = await req('/rest/v1/rpc/validar_usuario_ativo', {
        method: 'POST',
        noAuth: true,
        body: JSON.stringify({ p_id: id, p_login: login }),
      });
      return res === true;
    }

    // --- Estoque (movimentações e baixa automática) ---
    async function adminListarMovimentosEstoque(produtoId) {
      var qs = ['select=*,produtos(nome,categorias(nome,unidade))', 'order=data.desc,id.desc', 'limit=500'];
      if (produtoId) qs.push('produto_id=eq.' + Number(produtoId));
      var rows = (await req('/rest/v1/estoque_movimentos?' + qs.join('&'))) || [];
      return rows.map(function (m) {
        m.produto_nome = (m.produtos && m.produtos.nome) || '';
        m.categoria_nome = (m.produtos && m.produtos.categorias && m.produtos.categorias.nome) || '';
        return m;
      });
    }

    async function adminRegistrarMovimentoEstoque(dados) {
      return await req('/rest/v1/rpc/admin_registrar_movimento_estoque', {
        method: 'POST',
        body: JSON.stringify({
          p_produto_id: Number(dados.produto_id),
          p_tipo: dados.tipo || 'entrada',
          p_quantidade: Number(dados.quantidade) || 0,
          p_data: dados.data || null,
          p_numero_nf: String(dados.numero_nf || '').trim(),
          p_observacao: String(dados.observacao || '').trim(),
        }),
      });
    }

    async function excluirMovimentoEstoque(id, senha) {
      return await req('/rest/v1/rpc/excluir_movimento_estoque', {
        method: 'POST',
        body: JSON.stringify({ p_id: id, p_senha: senha }),
      });
    }

    // --- Backup / Exportação Completa ---
    async function adminExportarTudo() {
      var resultados = await Promise.all([
        req('/rest/v1/categorias?select=*&order=coluna.asc,ordem.asc,id.asc'),
        req('/rest/v1/produtos?select=*,categorias(nome,coluna,ordem)&order=ordem.asc,id.asc'),
        req('/rest/v1/pedidos?select=*,pedido_itens(*)&order=id.asc'),
        getConfig(),
        req('/rest/v1/despesas?select=*&order=data.asc,id.asc').catch(function () { return []; }),
        adminListarUsuarios().catch(function () { return []; }),
        req('/rest/v1/estoque_movimentos?select=*&order=data.asc,id.asc').catch(function () { return []; })
      ]);
      var cats = resultados[0] || [];
      var prods = (resultados[1] || []).map(function (p) {
        var copy = Object.assign({}, p);
        copy.categoria_nome = (p.categorias && p.categorias.nome) || '';
        return copy;
      });
      var pedidos = resultados[2] || [];
      var cfg = resultados[3] || {};
      var despesas = resultados[4] || [];
      var usuarios = resultados[5] || [];
      var estoqueMovimentos = resultados[6] || [];

      return {
        sistema: 'EISBERG',
        versao: '1.0',
        gerado_em: new Date().toISOString(),
        gerado_em_formatado: new Date().toLocaleString('pt-BR'),
        resumo: {
          total_categorias: cats.length,
          total_produtos: prods.length,
          total_pedidos: pedidos.length,
          total_despesas: despesas.length,
          total_usuarios: usuarios.length,
          total_movimentos_estoque: estoqueMovimentos.length,
        },
        configuracoes: cfg,
        categorias: cats,
        produtos: prods,
        pedidos: pedidos,
        despesas: despesas,
        usuarios: usuarios,
        estoque_movimentos: estoqueMovimentos,
      };
    }

    return {
      config: opts,
      setToken: setToken,
      getToken: getToken,
      auth: auth,
      getConfig: getConfig,
      getCachedConfig: readCachedCompanyConfig,
      salvarConfig: salvarConfig,
      adminExportarTudo: adminExportarTudo,
      getProximoCodigo: getProximoCodigo,
      getCatalogo: getCatalogo,
      criarPedido: criarPedido,
      adminListarPedidos: adminListarPedidos,
      adminGetPedido: adminGetPedido,
      adminSalvarPedido: adminSalvarPedido,
      adminAtualizarStatus: adminAtualizarStatus,
      adminCriarCategoria: adminCriarCategoria,
      adminAtualizarCategoria: adminAtualizarCategoria,
      adminListarProdutos: adminListarProdutos,
      adminCriarProduto: adminCriarProduto,
      adminAtualizarProduto: adminAtualizarProduto,
      excluirPedido: excluirPedido,
      excluirProduto: excluirProduto,
      excluirCategoria: excluirCategoria,
      adminListarDespesas: adminListarDespesas,
      adminSalvarDespesa: adminSalvarDespesa,
      excluirDespesa: excluirDespesa,
      adminListarUsuarios: adminListarUsuarios,
      adminSalvarUsuario: adminSalvarUsuario,
      excluirUsuario: excluirUsuario,
      loginUsuario: loginUsuario,
      validarUsuarioAtivo: validarUsuarioAtivo,
      adminListarMovimentosEstoque: adminListarMovimentosEstoque,
      adminRegistrarMovimentoEstoque: adminRegistrarMovimentoEstoque,
      excluirMovimentoEstoque: excluirMovimentoEstoque,
    };
  }

  return {
    DEFAULT_CONFIG: DEFAULT_CONFIG,
    createClient: createClient,
  };
});

