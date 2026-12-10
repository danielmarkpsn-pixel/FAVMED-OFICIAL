# FAVMED — Plano de migração da fila JSON para PostgreSQL relacional

Status: auditoria inicial concluída; desenho e execução ainda não aplicados à produção.
Branch de trabalho obrigatória: `migration/favmed-local-parity`.
Regra: não criar branch GitHub/Supabase adicional; não aplicar DDL nem escrita de dados no Supabase de produção durante esta etapa.

## 1. Linha de base observada (consulta somente leitura)

Consulta executada no projeto Supabase `qzjkoyqmjueosevzhxqa`, em 10/12/2026:

- `app_private.favmed_queue_days`: 7 dias, 324 itens de paciente no total.
- Distribuição: 02/12: 60; 03/12: 48; 04/12: 50; 05/12: 5; 07/12: 45; 09/12: 74; 10/12: 42.
- `app_private.favmed_queue_state`: 1 linha singleton, versão 12882; o campo queue dessa linha está vazio. A linha ainda funciona como contador/versão global.
- `public.favmed_finance_exam_events`: 1011 eventos em dezembro/2026, 324 patient_key distintos. A soma de total_amount na tabela consultada retorna zero/nulo; ela não pode ser usada isoladamente para atestar a preservação dos valores financeiros. A origem de preços/valores e os relatórios financeiros precisam ser auditados separadamente.
- Há 1 evento da Sala 5 na tabela financeira consultada; sua identidade e seu estado devem ser conferidos por chave de origem sem expor dados pessoais em logs.
- As tabelas relacionais `public.patients`, `public.patient_visits` e `public.visit_exams` existem, mas a listagem de tabelas mostrou zero linhas nelas. Não assumir que são a fonte atual da fila nem reutilizá-las sem um mapeamento e prova de compatibilidade.

A linha de base acima é um retrato da consulta, não uma garantia de que os dados permaneçam estáticos enquanto a clínica opera. Antes do backfill será necessário congelar uma fotografia lógica consistente, com horário e checksums, e repetir as contagens imediatamente antes da troca.

## 2. Dependências JSON identificadas

### Leitura e escrita operacional
- `favmed-cloud.js`: leitura via `favmed_get_queue`; leitura de versão via `favmed_get_queue_version`; escrita de snapshot via `favmed_update_queue_patients`; comandos profissionais via `favmed_apply_queue_operation`.
- `consultorio.html` (Recepção): usa `readQueue()` e `writeQueue(list)`; cadastro, edição, prioridade, chamadas da recepção, exclusão/limpeza e Sala 5 alteram snapshots.
- `consultorio.html` (Painel Profissional): lê a mesma fila e já usa comandos por operação para chamar, repetir, atender, cancelar e liberar. O fallback/local mode ainda trabalha com snapshots.
- `api/public-queue.js` e `sala/index.html`: Sala de Espera obtém uma projeção pública através de `favmed_get_public_queue`, com API same-origin/cache. O contrato JSON de leitura pode ser mantido na primeira fase, mas sua fonte deve passar a ser tabelas.
- `financeiro.html`: consulta o catálogo e os eventos financeiros estruturados; o Financeiro não deve depender de uma reconstrução incompleta do JSON da fila.

### Rotinas e triggers do banco
Rotinas que referenciam diretamente `favmed_queue_days` ou `favmed_queue_state`:
- `app_private.favmed_apply_queue_operation`
- `app_private.favmed_get_queue`
- `app_private.favmed_get_queue_version`
- `app_private.favmed_set_queue`
- `app_private.favmed_update_queue_patients`
- `public.favmed_get_public_queue`

Triggers em `app_private.favmed_queue_days`:
- captura de eventos do Financeiro;
- remoção dos eventos da Sala 5 quando o ASO é revertido;
- sincronização do diretório de pacientes do Laboratório;
- validação das transições do Painel Profissional;
- atualização da projeção pública.

Trigger em `app_private.favmed_queue_state`:
- broadcast Realtime acionado pela mudança da versão singleton.

A implementação atual de `favmed_apply_queue_operation` ainda bloqueia a linha do dia com `SELECT ... FOR UPDATE`, regrava o array JSON daquele dia e atualiza a linha singleton global de versão. O advisory lock por paciente reduz disputas lógicas, mas não remove a disputa física pela mesma linha diária.

### Anomalia identificada na validação de estados

Na fotografia consultada, 1 ficha de 03/12/2026 contém quatro serviços, mas somente dois objetos em `serviceStates`. Os serviços sem estado explícito são `Coleta / laboratório` (Sala 2) e `Audiometria` (Sala 3). A ficha tem status agregado `Atendido`, mas isso não comprova que cada serviço foi concluído: os eventos financeiros observados para essa ficha também não incluem esses dois serviços.

Regra aplicada ao backfill conforme instrução explícita do usuário de considerar todos os exames realizados: serviços sem estado individual ou com estado em branco recebem `Liberado` no destino relacional. Isso é uma **assunção de migração autorizada**, não um fato encontrado no JSON. A origem permanece rastreável: `state_present=false` quando a chave não existe e `status_source='user_assumption_all_exams_performed'`; o campo `original_state` mantém o valor original (inclusive null). O `original_payload` JSON integral permanece intacto. Essa regra não cria eventos financeiros nem inventa preços. Nenhuma alteração é feita na fila JSON nem nos eventos financeiros de produção.

### Campos encontrados no JSON atual
A amostra agregada contém identidade e dados cadastrais (id, nome, CPF, nascimento, empresa, convênio/id, função, documento), dia/horário/ordem, sala(s), serviço(s), tipos de exame, exames por sala, estados por serviço, status geral, prioridade, timestamps de chamada/atendimento/liberação, chamada da recepção e campos da Sala 5 (ASO pendente/realizado). O backfill deve tratar campos opcionais e ausentes, e não pode descartar chaves desconhecidas sem registrá-las.

## 3. Modelo relacional proposto

Criar estrutura operacional privada, sem expor tabelas de escrita diretamente pelo Data API:

1. `app_private.favmed_queue_entries`
   - uma linha por ficha/paciente na fila do dia;
   - chave de origem textual preservada (os IDs atuais não são UUIDs);
   - service_day, posição, dados cadastrais/snapshot, empresa, convênio, função, documento, status agregado, prioridade e timestamps;
   - restrição única apropriada para a chave de origem e dia, sem pressupor que um CPF identifica uma única ficha.

2. `app_private.favmed_queue_entry_services`
   - uma linha por serviço/sala associado à ficha;
   - status individual (Aguardando, Chamado, Atendendo, Liberado), call label, timestamps, ordem e metadados de transição;
   - chave única por ficha + serviço, permitindo que dois serviços/pacientes diferentes sejam atualizados em linhas independentes.

3. `app_private.favmed_queue_entry_exams` e, se necessário, `app_private.favmed_queue_entry_types`
   - uma linha por exame selecionado, associada à ficha e sala, com ordem e texto original;
   - preservar exatamente nomes, grafia, duplicidades históricas e ordem existentes; deduplicação de catálogo não pode alterar registros antigos.

4. `app_private.favmed_queue_reception_calls` (ou colunas equivalentes na ficha)
   - estado e rótulo da chamada de recepção, sem misturar com o estado profissional por serviço.

5. `app_private.favmed_queue_day_versions`
   - versão por dia, em vez de uma linha singleton global. A atualização de um paciente não deve exigir lock de uma linha global de versão.

6. `app_private.favmed_queue_operations`
   - manter idempotência por operation_id, ator, payload e resultado; adicionar retenção/limpeza controlada e RLS de defesa em profundidade. A função privilegiada deve continuar validando o perfil e o ator.

O JSON original pode ser mantido temporariamente como arquivo/snapshot de auditoria e rollback, fora do caminho de escrita operacional. Não será fonte primária depois da troca validada. Não apagar nem truncar as tabelas JSON antigas durante a fase de estabilização.

## 4. Regras que precisam ser preservadas

- Recepção: cadastro, edição, seleção de salas e exames, prioridade, chamada da recepção, ficha, exclusão e limpeza manual.
- Painel Profissional: CHAMAR → ATENDER → LIBERAR; repetir chamada e cancelar chamado; transições concorrentes com validação e idempotência.
- Sala de Espera: somente leitura, sem mutações/reconciliação no refresh; continuar exibindo pacientes chamados e os dados públicos mínimos.
- Sala 5: não aparecer no painel profissional; Recepção controla SL5 PENDENTE/SL5 REALIZADO; reversão exige confirmação e retira/estorna o evento financeiro correspondente.
- Financeiro: eventos idempotentes por source_key; manter empresa, convênio, atendimento, exame, sala, quantidade, valor unitário/total e data; não recalcular ou sobrescrever dezembro usando apenas o estado atual da fila.
- Laboratório: manter sincronização do diretório de pacientes e seus vínculos de origem.
- Realtime: invalidar/atualizar a tela por dia ou por evento, sem depender do contador global como gargalo.
- Modo local/servidor e compatibilidade de importação/exportação: mapear separadamente; não remover fallback até testes explícitos.

## 5. Migração segura em fases

### Fase A — auditoria e baseline
- Mapear todas as leituras/escritas, RPCs, funções, triggers, APIs e telas.
- Capturar snapshot consistente dos JSONs de todos os dias e das tabelas financeiras/catálogos relacionadas.
- Registrar contagens, valores, chaves únicas, distribuição por dia/sala/estado e checksums determinísticos.
- Identificar fonte real dos preços/valores, pois total_amount dos 1011 eventos consultados não fornece uma soma confiável.

### Fase B — schema sombra
- Criar tabelas e índices relacionais em migration versionada no repositório.
- RLS habilitado em todas as tabelas; sem acesso direto anon/authenticated. Acesso somente pelas RPCs autorizadas.
- Não aplicar a migration ao banco de produção nesta etapa.

### Fase C — backfill idempotente
- Transformar cada elemento JSON em ficha, serviços e exames relacionais, preservando IDs de origem, datas, ordem, estados, timestamps e metadados.
- Fazer upsert determinístico e registrar linhas não mapeadas/erros em relatório; não descartar silenciosamente.
- Manter o JSON original intacto para comparação e rollback.

### Fase D — leitura paralela e comparação
- Implementar RPCs que leem as tabelas relacionais e retornam inicialmente o mesmo contrato JSON esperado pelas telas.
- Comparar a leitura relacional com a leitura JSON por dia e por paciente; comparar conteúdo canônico campo a campo, não apenas totais.
- Validar Recepção, Painel Profissional, Sala de Espera, Financeiro e Sala 5 com dados sintéticos e testes de regressão.

### Fase E — escrita relacional em preview
- Trocar cada mutação para comandos específicos por ficha/serviço, usando transação, bloqueio da linha-alvo e operation_id idempotente.
- Atualizar somente linhas afetadas; não regravar todos os pacientes do dia.
- Implementar triggers/eventos equivalentes para Financeiro, Sala 5, Laboratório, projeção pública e Realtime.
- Fazer teste de concorrência com pacientes e serviços diferentes, repetição do mesmo operation_id, duas telas simultâneas e reversões.

### Fase F — corte controlado
- Só depois de paridade completa, backup verificável e aprovação explícita, ativar a leitura/escrita relacional no ambiente escolhido.
- Manter JSON antigo em modo somente leitura por período de observação.
- Rollback deve restaurar o caminho anterior sem reconstruir dados a partir de relatórios.
- Aposentar JSON apenas após aceite formal e nova cópia de segurança.

## 6. Critérios obrigatórios de aceite

- Zero perda/duplicação de fichas, serviços ou exames na comparação canônica.
- 1011 eventos financeiros de dezembro preservados como baseline observada, com source_key, paciente, data, empresa, convênio, sala e exame conferidos.
- Valores financeiros comparados com a fonte correta de preços/lançamentos e com o relatório mensal; divergência zero ou explicada e aprovada.
- Eventos Sala 5 realizados e reversões reproduzidos corretamente.
- Nenhum refresh da Sala de Espera altera dados.
- Testes simultâneos não bloqueiam pacientes/serviços independentes e não duplicam eventos financeiros.
- Nenhuma escrita/migration em produção antes da autorização explícita.

## 7. Risco de segurança observado

A listagem do Supabase sinalizou `app_private.favmed_queue_operations` com RLS desabilitado. A migration que a criou revoga privilégios de `public`, `anon` e `authenticated`, e as chamadas são feitas por função privilegiada. Portanto, não habilitar RLS às cegas sem validar o owner e o caminho de acesso; tratar como item de defesa em profundidade, definir política deny-by-default e testar a função de idempotência antes de qualquer mudança. Não foi aplicada correção nesta auditoria.

## 8. Estado desta entrega — atualização de 10/12/2026

- Migration `20261210140000_favmed_relational_queue_shadow_schema.sql` aplicada ao Supabase oficial `qzjkoyqmjueosevzhxqa`, após solicitação do usuário para implementar e testar diretamente no projeto existente.
- As seis tabelas sombra foram criadas em `app_private`, com RLS habilitado, políticas deny-all e sem privilégios diretos de leitura para `anon` e `authenticated`.
- A função de backfill foi executada com sucesso, sem alterar nem apagar as tabelas JSON de origem.
- Primeira carga: 7 dias, 324 fichas, 667 serviços, 1009 exames e 325 tipos de exame.
- Validação agregada: paridade exata entre origem e destino para fichas, serviços, exames e tipos; 324 de 324 payloads originais conferidos por igualdade JSONB (`original_payload = payload`).
- Idempotência: segunda execução inseriu zero fichas, zero serviços, zero exames e zero tipos.
- Estados sem informação individual: 2 serviços foram registrados como `Liberado` pela assunção explicitamente autorizada pelo usuário, identificados com `status_source='user_assumption_all_exams_performed'`; os outros 665 estados vieram da fonte.
- A fila JSON permanece intacta e continua sendo a fonte operacional. A versão JSON observada antes/depois do backfill permaneceu 12885; não houve alteração de conteúdo da fila pela migração.
- O ledger financeiro de dezembro permaneceu com 1011 eventos na conferência após a carga. Nenhum preço ou valor financeiro foi inventado nem alterado.
- **Ainda não houve corte do frontend:** Recepção, Painel Profissional, Sala de Espera, Financeiro e Sala 5 continuam lendo/escrevendo pelo caminho JSON atual. As tabelas relacionais estão em modo sombra.
- Portanto, esta etapa comprova criação, backfill, paridade dos dados e idempotência; ainda não comprova o comportamento funcional ou concorrente do FAVMED usando as tabelas relacionais.
- Próxima etapa: criar RPCs relacionais de leitura/escrita e implementar uma leitura paralela comparativa no Preview, mantendo o JSON como caminho ativo até a validação funcional e concorrente.

## 9. Conciliação financeira — auditoria complementar de 10/12/2026

A comparação correta usa `service_day + patient_key + room_name + exam_name`, e não o nome digitado do paciente: o nome pode ter sido corrigido depois que o evento foi lançado. Com a chave estável, a comparação da fila atual com o ledger financeiro encontrou 6 diferenças pontuais em 03–09/12: cinco eventos de `Hemograma C.` e um evento de exame `TESTE` não aparecem no snapshot JSON atual. Isso não autoriza apagar eventos: a função `capture_finance_events_from_queue` usa `ON CONFLICT (source_key) DO NOTHING`, portanto o ledger é histórico e pode conter exames registrados antes de uma edição posterior da fila. Os dois serviços sem `serviceStates` da ficha auditada de 03/12 não geraram eventos financeiros correspondentes; não devem ser marcados como realizados.

Retrato atual da tabela `public.favmed_finance_exam_events` para dezembro/2026:
- 1.011 eventos, 324 pacientes distintos e 1.011 `source_key` distintos; nenhum grupo de `source_key` duplicado.
- Os 1.011 eventos estão com `unit_amount` e `total_amount` nulos.
- `public.favmed_insurance_exam_prices` tem zero registros; os 324 snapshots atuais da fila também não possuem `examPriceSnapshot`.
- Há 3 eventos cujo `exam_name` é `TESTE`. Eles permanecem preservados no ledger; a eventual exclusão da visualização dos relatórios deve ser tratada como regra de apresentação separada, sem apagar o histórico.

A RPC `public.favmed_finance_exam_report_data` monta os preços a partir de `favmed_finance_exam_events` e de `favmed_insurance_exam_prices`. Como ambos os caminhos estão sem valores cadastrados na fotografia consultada, o relatório apresenta exames sem preço e não pode atestar o consolidado monetário. Não inventar valores nem recalcular dezembro durante esta migração. A conciliação monetária exige recuperar/confirmar a tabela de preços correta ou o lançamento externo que a clínica usa e comparar os valores antes do corte.

**Regra de migração:** preservar integralmente todos os eventos financeiros existentes, inclusive eventos que não aparecem mais no snapshot atual da fila. A validação financeira deve comparar contagem, `source_key`, dados de identificação, datas, convênio, empresa, sala e exame antes/depois; a igualdade com a fila JSON atual não é critério de aceite para um ledger histórico.


## 10. Ambiente de validação e limites

Em 10/12/2026, o usuário autorizou seguir diretamente no projeto Supabase oficial, sem criar outro ambiente e mantendo o JSON original. A branch `main` é a base de produção; não foi criada branch nem projeto adicional.

A migration e o backfill foram executados no projeto oficial, limitados às novas tabelas sombra. A origem JSON e o ledger financeiro não foram modificados. Como o Preview Vercel utiliza o mesmo projeto Supabase oficial, ele não constitui isolamento de banco.

Os testes realizados nesta etapa são de criação de schema, RLS/privilégios, backfill, paridade agregada, igualdade do payload original e idempotência. Não foram realizados ainda testes de escrita/leitura pelas telas, carga concorrente, rollback operacional ou failover entre JSON e relacional. Não declarar a migração concluída nem comutar o frontend até que esses testes sejam implementados e aprovados.
