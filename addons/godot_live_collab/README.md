# Godot Live Collab 3.2

Colaboração ao vivo dentro do editor da Godot: duas ou mais pessoas trabalhando no mesmo projeto como se
estivessem numa **pasta compartilhada**. Quem cria ou edita algo, todos veem — nos dois sentidos, em tempo real.
E quem trabalhou separado (offline, em outra sessão) pode entrar de novo: o trabalho dos dois lados é **mesclado**,
e o que conflita fica esperando a sua decisão, sem nada ser sobrescrito.

> Testado na **Godot 4.7.2** (Windows 11). Funciona **só em rede local** (LAN) ou em VPN que simula LAN, como o
> **Radmin VPN**. Use em projetos com backup/controle de versão: é um plugin que mexe em arquivos do projeto.
> Cada sessão aceita o host e até **16 colegas** (os testes automatizados usam dois editores).

## O que é sincronizado

| Camada | O que acontece |
|---|---|
| **Cenas** (ao vivo) | Criar, apagar, renomear, mover, reordenar e *reparentar em novo nó*; propriedades (inclusive de scripts exportadas); recursos embutidos compartilhados; referências entre nós; grupos; **conexões de sinais** (aba *Nó → Sinais*, com argumentos extras/descartados); cenas instanciadas; scripts anexados. Arrastar no viewport aparece ao vivo para os outros. Nomes e ordem dos filhos são decididos pelo host, então todos terminam **idênticos** (nada de `Player2`). Edições de outras pessoas marcam a cena como modificada `(*)`, então o editor pergunta se quer salvar ao fechar. Quando alguém salva uma cena que está **instanciada** numa cena aberta aqui, a instância é atualizada na hora. |
| **Scripts** (ao vivo) | Digitação simultânea (até no mesmo ponto) converge nos dois lados. Edições remotas entram como inserções/remoções mínimas: seu cursor, seleção e rolagem não pulam. Cursores e seleções dos colegas aparecem coloridos com o nome. |
| **Arquivos e pastas** (pasta compartilhada) | Criar, editar, mover, renomear e apagar qualquer arquivo **ou pasta (inclusive vazia)** de `res://` (texturas, áudio, cenas, `.tres`, `.import`, `.uid`…). Alterações chegam aos outros em ~1 segundo; o painel *Sistema de Arquivos* dos outros é atualizado sozinho e os assets são importados. Arquivos grandes vão em pedaços por um canal separado, sem travar a edição ao vivo. Antes de sobrescrever ou apagar, guarda cópia em `res://.glc_backup/`. |
| **Project Settings** | Input Map, Autoloads, display, física, camadas, grupos globais… O `project.godot` é salvo logo depois. Ao entrar, mesclagem por configuração (veja abaixo). |
| **Chat** | Mensagens para todos ou privadas, com nome, cor e horário; entradas/saídas; histórico para quem entra depois; caminhos `res://…` viram links que abrem o arquivo. |
| **Presença** | Ponteiro do mouse no editor 2D (em coordenadas de mundo), câmera no 3D, seleção de nós (contorno no viewport e linha colorida no dock da Cena). |
| **Salvar** | Quando alguém salva uma cena ou script que você também tem aberto, o seu é salvo também. |

Nada é gravado dentro das suas cenas (sem metadados do plugin).

## Instalação

1. Copie `addons/godot_live_collab/` para a pasta `addons/` do projeto. **Todos devem ter a mesma versão do plugin.**
   Ao atualizar o plugin, **reinicie a Godot** (as classes novas são registradas na abertura do projeto).
2. *Projeto → Configurações do Projeto → Plugins* → ative **Godot Live Collab**.
3. Aparece o menu **Live Collab** na barra de menus do editor (ao lado de *Ajuda*) e, na barra de ferramentas, um
   indicador com um ponto colorido (cinza: fora de sessão · verde: conectado · amarelo: conectando · laranja: há
   conflitos · vermelho: erro), o número de pessoas, conflitos e mensagens não lidas. Clicar nele abre o mesmo menu.
   (Em janelas estreitas a barra de ferramentas da Godot corta o indicador; o menu continua lá.)
   O painel **Live Collab** (acoplado à direita) continua com os detalhes: sessão, chat, pessoas, atividade, arquivos
   e opções. Na primeira vez, um guia curto é exibido (depois em *Live Collab ▸ Ajuda e solução de problemas*).

## Como usar

**Host** (quem organiza a sessão):
1. *Live Collab ▸ Hospedar sessão…* → seu nome, cor, uma senha (recomendado) e a porta (padrão 24680) → **Hospedar**.
2. O painel *Sessão* mostra seus IPs por rede (*rede local*, *Radmin VPN*…). O botão **Copiar endereço** copia
   `IP:porta` (preferindo o IP do Radmin, se houver).

**Colegas:**
1. Tenham uma cópia do projeto (git, zip…). Não precisa estar idêntica (veja *Trabalhar separado* abaixo).
2. *Live Collab ▸ Entrar em sessão…* → a sessão do host aparece sozinha na lista (a rede só é consultada enquanto essa
   lista está na tela): clique duplo para entrar, ou digite o IP do host e a porta.
   O painel *Sessão* do dock tem os mesmos campos.

**O que acontece ao entrar:** primeiro as cenas e scripts abertos com alterações não salvas são salvos (opção
*Salvar cenas/scripts abertos antes de sincronizar*), para que o seu trabalho mais recente participe da comparação.
Depois cada arquivo é comparado com o do host e com a última versão que vocês tinham em comum (veja abaixo). As cenas
e scripts abertos passam a mostrar o estado combinado, e a **cena em que o host está trabalhando é aberta
automaticamente** assim que o arquivo dela chega (opção na aba *Opções*; não acontece nas reconexões automáticas).

## Trabalhar separado e juntar depois

Cada máquina guarda em `res://.godot/glc/` (fora do controle de versão) o **último estado que combinou com a sessão**:
o hash de cada arquivo, uma cópia comprimida dos arquivos de texto (até 2 MB) e os valores das Project Settings. Isso é
a *base* da mesclagem em 3 vias. Ao entrar de novo, cada arquivo cai num destes casos:

| Situação | O que acontece |
|---|---|
| Mudou só no host | A versão do host vem para cá (a sua, igual à base, vai para o backup). |
| Mudou só aqui | A sua vai para o host. |
| Apagado só de um lado (o outro não mexeu) | Apagado do outro lado também, com backup. |
| Mudou dos dois lados | **Mesclagem em 3 vias.** Sem conflito, é aplicada sozinha (opção *Mesclar automaticamente*, ligada por padrão). Com conflito, o arquivo fica **retido**. |
| Criado dos dois lados com conteúdo diferente, ou sem base (primeira vez com este plugin) | Retido como conflito (sem base não dá para saber quem mudou o quê). Um clique aplica as versões do host em todos. |
| Apagado de um lado, alterado do outro | Retido como conflito: nada é apagado sem você decidir. |
| `.import` / `.uid` | Sempre a do host (são gerados pela Godot e precisam bater com os do host). |

**Como cada tipo é mesclado:**
* **Cenas e recursos (`.tscn`, `.tres`)**: por **nó e propriedade**, identificando os nós pelo `unique_id` que a
  Godot 4.7 grava (ou pelo caminho, em arquivos antigos). Mudanças em nós ou propriedades diferentes se juntam;
  nós criados, apagados, renomeados, movidos ou reordenados de um lado só são aplicados; recursos externos e
  conexões de sinais são reconciliados. Conflito real = a mesma propriedade do mesmo nó mudou dos dois lados com
  valores diferentes, ou um lado apagou um nó que o outro alterou (o padrão é manter o nó). O resultado é validado
  (precisa abrir como cena) antes de ser oferecido; se não validar, cai para a mesclagem por linhas.
* **Scripts e outros textos**: por linhas (diff3). Trechos diferentes se juntam; o mesmo trecho mudado dos dois
  lados é um conflito, que pode ser resolvido escolhendo um lado, os dois em ordem, ou editando à mão.
* **Binários** (imagens, áudio…): não há mesclagem; escolha a versão.
* **Project Settings**: por configuração. Mudou só aqui → fica e vai para o host (ex.: uma ação do Input Map criada
  offline). Mudou só no host → vem do host. Mudou dos dois lados → a sessão usa a do host por enquanto (ela precisa
  de um valor só) e a sua vira uma **decisão pendente** na janela de Conflitos (marcada com ⚙): *Manter a minha*
  aplica o seu valor de novo e o envia para todos; *Usar a do host* encerra a pendência. A pendência fica guardada
  (vale também depois de fechar o editor) e o `project.godot` de antes fica no backup. Na primeira entrada (sem
  base), valem as do host, com o mesmo backup. Se o backup do `project.godot` falhar, nada é aplicado e um erro
  avisa.

**A janela de conflitos** (*Live Collab ▸ Conflitos…*, ou o indicador laranja): para cada arquivo retido mostra
quem fez a outra versão, quando, o tipo de conflito, a prévia do resultado e cada trecho/propriedade em conflito com
a escolha (seu / do host / os dois). Decisões: **Manter a minha**, **Usar a do host**, **Aplicar mesclagem**,
**Editar à mão** (o texto mesclado é editável; marcadores `<<<<<<<` impedem aplicar) ou **Decidir depois**. Botões
em lote: usar as versões do host em todos, manter as suas em todos, ou aplicar as mesclagens sem conflito.
Enquanto um arquivo está retido, **o seu arquivo no disco não é tocado**, suas edições nele não são enviadas e as
versões novas que chegam ficam guardadas à parte. Ao sair da sessão o conflito continua e volta na próxima entrada.

**Estado da sincronização** (*Live Collab ▸ Estado da sincronização…*, aba *Estado* da mesma janela): o que a
sincronização está fazendo agora, arquivo por arquivo — baixando (com %), enviando, aguardando a confirmação do
host, aceito e chegando, aguardando você fechar o arquivo no editor, para apagar quando fechar, em conflito — e um
resumo da última entrada (quantos recebidos, enviados, apagados, em conflito). Vazio = tudo em dia. Clique duplo num
conflito leva à decisão.

**Edições ao mesmo tempo num arquivo fechado** (ex.: duas pessoas salvam o mesmo `.txt` ou `.tres` no mesmo segundo):
cada versão enviada diz em qual se baseou; o host aceita a primeira e devolve a segunda, que é mesclada no cliente e
reenviada. Nenhuma das duas edições se perde. Cenas e scripts **abertos** continuam com a edição ao vivo (OT/modelo
de cena), sem essa etapa.

**Backup e desfazer:** toda substituição ou remoção feita pelo plugin copia antes o arquivo para
`res://.glc_backup/<data_hora>/…` (várias versões no mesmo minuto não se sobrescrevem). *Live Collab ▸ Histórico de
sincronização…* lista cada decisão (o que foi recebido, mesclado, mantido, apagado) com o backup correspondente e o
botão **Restaurar a cópia anterior** (a cópia volta e é enviada à sessão como uma alteração normal). O backup do
`project.godot` não é restaurado por esse botão — a Godot mantém as configurações na memória e sobrescreveria o
arquivo —: abra a cópia e ajuste em *Projeto ▸ Configurações do Projeto*. Se o host trocar uma cena que você tem
aberta, a versão aberta também é salva em backup antes.

### Rede: só local (e Radmin VPN)

* O transporte é **ENet (UDP)**. Não existe modo internet/túnel: a sessão só funciona entre máquinas da mesma rede.
* Com a opção **"Host: aceitar só rede local / VPN"** (ligada por padrão), o host recusa qualquer conexão que não venha
  de um endereço local antes mesmo da autenticação: `10.x`, `172.16–31.x`, `192.168.x`, `127.x`, link-local,
  `26.x` (Radmin VPN), `25.x` (Hamachi), `100.64–127.x` (Tailscale) e equivalentes IPv6.
* A **descoberta automática** usa UDP na porta **24679** (consulta por broadcast em cada placa de rede, inclusive a do
  Radmin). O host só responde a endereços locais. Quem procura só envia consultas enquanto a lista de sessões está
  na tela (diálogo *Entrar* ou aba *Sessão*): um editor parado não gera tráfego. Pode ser desligada na aba *Opções*.
* A senha nunca trafega: a entrada usa desafio HMAC **nos dois sentidos** (o cliente prova a senha ao host e o host
  prova ao cliente, então um "host falso" na rede não consegue se passar pelo verdadeiro). O conteúdo da sessão
  **não é criptografado** — por isso o plugin fica restrito à rede local/VPN (o Radmin VPN já criptografa o túnel
  entre os membros da rede dele). Use sempre uma senha.
* O cliente também se recusa a conectar num endereço fora da rede local/VPN quando a opção está ligada.
* A sessão tem formato de estrela: se o host fechar, a sessão acaba; os clientes tentam reconectar sozinhos
  (opção *Reconectar automaticamente*).
* **Passar o host para outra pessoa** (*Live Collab ▸ Passar o host para ▸ nome*, ou o botão na aba *Pessoas*):
  todos salvam as cenas e scripts abertos (opção *Salvar … antes de sincronizar*), a pessoa escolhida abre a sessão
  na mesma porta e com a mesma senha, e os outros — o host antigo também — reconectam a ela em alguns segundos. Na
  reconexão vale a mesma conferência/mesclagem de sempre, então nada feito antes da troca se perde. O endereço usado
  é o IP dessa pessoa como o host a via (se ela estava na mesma máquina do host, o endereço do host). A pessoa
  precisa conseguir abrir a porta no firewall dela. A troca é em duas etapas: todos confirmam a proposta e só então
  o host manda seguir; se a pessoa escolhida não confirmar (saiu, a rede caiu), a troca é cancelada e a sessão
  continua com o host atual — ninguém fica com duas sessões.
  **Migração automática quando o host cai** não existe: os clientes tentam reconectar ao mesmo host. Eleger outro
  host sozinho exigiria que todos concordassem sobre quem assume (sem isso a sessão pode se dividir em duas); fica
  para o futuro. Se o host cair de vez, outra pessoa hospeda e os demais entram — o trabalho é mesclado na entrada.
* Integridade: cada arquivo transferido é conferido por SHA-256 antes de ser gravado (transferência corrompida é
  descartada e pedida de novo); a gravação é atômica (arquivo temporário + troca), com backup.
* Mensagens do chat têm o nome e a cor carimbados pelo host a partir da tabela de pessoas da sessão: ninguém
  consegue escrever em nome de outra pessoa.
* **Tempo real mesmo em segundo plano:** sem foco, a Godot normalmente desacelera para ~10 quadros/s, o que
  atrasaria cada mensagem em até 100 ms. Durante a sessão o plugin mantém o editor respondendo (opção
  *Tempo real mesmo com a janela da Godot em segundo plano*, ligada por padrão); ao sair da sessão o comportamento
  normal volta.
* Arquivos pequenos (scripts, cenas, recursos até 128 KB) viajam junto com o aviso de mudança, e um arquivo usado por
  uma edição (ex.: o script recém-criado no *Anexar Script*) é sempre enviado **antes** dela: do outro lado o nó já
  aparece com o script, sem espera.

#### Usando com Radmin VPN

1. Todos instalam o Radmin VPN e entram na **mesma rede** do Radmin (o host cria a rede com nome e senha).
2. O host clica em **Hospedar** no Live Collab. No painel aparece o IP `26.x.x.x` marcado como *Radmin VPN*.
3. Os colegas veem a sessão na lista automaticamente (ou digitam o IP `26.x.x.x` do host).

#### Firewall do Windows

Na primeira vez que hospedar, o Windows pergunta se a Godot pode usar a rede: **permita em redes privadas**.
Se ninguém conseguir entrar, libere no firewall do host a porta **UDP 24680** (sessão) e **UDP 24679** (descoberta),
ou o executável da Godot. A rede do Radmin VPN deve estar como *rede privada* no Windows.

## Chat

*Live Collab ▸ Chat* (ou a aba **Chat** do painel). Mensagens para **Todos** ou privadas (**→ nome**); cada linha
tem horário, nome e cor; entradas e saídas aparecem como linhas de sistema. Quem entra depois recebe as últimas
200 mensagens públicas do host (sem repetir as que já tinha). Mensagens não lidas aparecem no título da aba, no
menu e no indicador da barra; com o chat fora da tela, chega um aviso no canto do editor (opção *Avisos*).
Caminhos `res://…` numa mensagem viram links: clicar abre a cena/script e seleciona o arquivo no *Sistema de
Arquivos*. As mensagens vão pelo canal de controle (pequenas e confiáveis): não esperam atrás de transferências de
arquivos nem atrasam a edição ao vivo.

## Logs e diagnóstico

* Tudo passa por um log com níveis (DEBUG, INFO, AVISO, ERRO, CRÍTICO). A mesma mensagem repetida em 10 s é
  **contada** em vez de repetida: sai uma linha só com "(repetido N× em S s)". Nada é descartado em silêncio.
* No console da Godot: INFO/DEBUG só com a opção *Log detalhado*; avisos em amarelo; erros e críticos sempre
  aparecem (e erros também viram aviso no canto do editor). O painel *Atividade* mostra o feed completo.
* O log também vai para `res://.godot/glc/logs/glc.log` (até 1 MB, com rotação).
  *Live Collab ▸ Ajuda ▸ Copiar diagnóstico* copia versões, estado da sessão e as últimas linhas do log (sem
  senha nem conteúdo de arquivos) para colar num relato de problema.

## Se algo não sincronizar

* **Mesma versão nas duas máquinas.** Copie a pasta `addons/godot_live_collab` para todas e **reinicie a Godot**
  (ou desative e reative o plugin). Quem tiver uma versão diferente é recusado ao entrar ("versões incompatíveis").
* **Edição de script ao vivo** acontece no editor de scripts da própria Godot. Com editor externo (VS Code etc.), as
  mudanças chegam aos outros quando você **salva**. Para ver as teclas do colega em tempo real, abra o mesmo script;
  se você abrir depois, recebe na hora o texto atual dele (inclusive o que ainda não foi salvo).
* A árvore da cena mostra a cena que **você** está editando: mudanças numa cena que está em outra aba aparecem quando
  você muda para ela.
* O painel *Live Collab → Atividade* mostra o que está acontecendo (arquivos recebidos, ressincronizações...). Os avisos
  no canto da tela ficam só para eventos da sessão (alguém entrou/saiu, erros).

## Boas práticas

* O host é a referência da sessão ao vivo: quando alguém abre uma cena ou script que ainda ninguém tem aberto, vale
  a versão do disco do host — que, na entrada, já recebeu as suas mudanças feitas fora da sessão (mescladas). Uma
  versão aberta que seja trocada vai para `res://.glc_backup/` e, nos scripts, `Ctrl+Z` ainda recupera o texto anterior.
* Arquivos abertos no editor (cena/script) não são sobrescritos nem apagados "por baixo" de você; isso acontece quando
  você os fecha (o painel *Arquivos* mostra quantos estão aguardando).
* Para colaborar com git, faça commits de uma máquina só (a do host) ou combine quem commita; adicione `.glc_backup/` ao
  `.gitignore` (a base da mesclagem fica em `.godot/glc/`, que a Godot já ignora).
* A primeira entrada de cada máquina com esta versão não tem base: arquivos diferentes do host aparecem como conflito
  "sem versão comum". Se a sua cópia é simplesmente mais antiga, use *Usar as versões do host em todos* (com backup).

## Limitações conhecidas

* Filhos "editáveis" de cenas instanciadas e o comando *Tornar Local* não são sincronizados ao vivo (chegam quando a
  cena é salva e reaberta).
* Conexões de sinais são sincronizadas entre nós da própria cena; conexões para nós *dentro* de cenas instanciadas, não.
* Edição ao vivo de scripts vale para os abertos no **editor de scripts** (GDScript/C#). Shaders e arquivos de texto
  chegam pela sincronização de arquivos (ao salvar).
* Edições remotas entram no histórico de desfazer (`Ctrl+Z`) do editor de script local, como qualquer outra edição;
  nas cenas, edições remotas não entram no seu histórico de desfazer.
* Cenas ainda sem caminho (nunca salvas) só entram na sincronização depois de salvas.
* Recursos externos (`.tres`) editados no Inspetor chegam aos outros quando são **salvos** (via arquivos).
* Câmera 3D: usa o primeiro viewport 3D. Arquivos maiores que 128 MB são ignorados.
* `project.godot`, `export_presets.cfg`, `.godot/` e `.git/` não são copiados como arquivos.
* Se a cópia ao vivo de uma cena de alguém ficar inconsistente, o plugin pede o estado ao host (ressincroniza); as
  operações locais daquela cena ainda não confirmadas naquele instante são substituídas pelo estado do host (a cena
  aberta é salva em backup antes quando o host troca o arquivo). *Live Collab ▸ Forçar ressincronização das cenas*
  faz isso manualmente.
* Mesclagem: arquivos de texto acima de 2 MB não guardam base (viram "escolha uma versão" se mudarem dos dois
  lados); binários nunca são mesclados.
* Não há criptografia do conteúdo nem migração automática quando o host cai (veja *Rede*; a troca planejada existe).
* Arquivos grandes (acima de 4 MB) têm o hash calculado numa thread separada e são enviados em fluxo, pedaço por
  pedaço; quem recebe calcula o hash e grava num arquivo temporário (`.godot/glc/incoming/`) conforme os pedaços
  chegam, e no fim só troca o arquivo de lugar (o anterior é movido para o backup). Medido com um arquivo de 64 MB
  entre dois editores na mesma máquina: maior intervalo entre quadros de 8 ms (indexando) e 16 ms (enviando) em
  quem envia, e 125 ms em quem recebe. Se o arquivo mudar enquanto é enviado, quem recebe descarta a versão e pede
  de novo. Arquivos acima de 128 MB não são sincronizados.

## Testes

* **Unitários (sem editor):**
  `godot --headless --path <projeto> -s res://addons/godot_live_collab/tests/unit_tests.gd`
  (OT de texto e modelo de cena sob concorrência aleatória, protocolo, endereços LAN, pastas, conexões de sinais,
  diff3, mesclagem de `.tscn`/`.tres` — inclusive carregando o resultado na Godot —, matriz de classificação da
  reconciliação, base de sincronização, estratégias por tipo de arquivo, limite de repetição do log).
* **Integração com dois editores reais (Windows / PowerShell):**
  `powershell -ExecutionPolicy Bypass -File addons\godot_live_collab\tests\integration\glc_kit.ps1 -Godot C:\caminho\Godot_v4.7.2-stable_win64_console.exe`
  Sem `-Scenarios`, roda o conjunto padrão (26 cenários; todos aprovados na 3.2). Para escolher:
  `-Scenarios offline_merge,concurrent_save`. Cenários de mesclagem: `offline_merge` (trabalho offline
  dos dois lados: texto, cena, apagar × alterar, decisões e backups), `concurrent_save` (o mesmo arquivo salvo ao
  mesmo tempo, 3 rodadas), `settings_merge` (Project Settings, inclusive a decisão pendente), `ui_chat` (menu,
  diálogos e chat entre dois editores), `handoff` / `handoff_cancel` (passar o host; troca cancelada),
  `presence_highlight` (destaque de seleção no dock da Cena), `big_file` (arquivos de 24 e 64 MB, medindo a
  maior pausa entre quadros) e `conflict_gui` (janela de Conflitos operada por cliques na lista e teclado nos
  botões, aba Estado). Com `-Gui` os dois editores abrem com janela (desenho real, tamanho real das janelas,
  teclado de verdade): use para `conflict_gui`, `ui_chat`, `script_gui` e `attach_dialog`. Também há a versão bash
  (`run_all.sh`) para Linux/macOS.
* **Com o seu próprio projeto** (cópias; o original nunca é tocado):
  `glc_kit.ps1 -Godot <exe> -Scenarios real_project -HostProject C:\caminho\MeuJogo -ClientProject empty -StrictErrors -Timeout 260`
  O host é uma cópia do projeto; o cliente é um projeto novo só com o plugin (`empty`) ou a cópia de outro projeto.
  O cenário entra na sessão, baixa tudo, abre a cena do host, testa seleção, edição ao vivo nos dois sentidos, outra
  cena e uma cena nova, e no fim compara a árvore e os arquivos. `-StrictErrors` reprova se aparecer qualquer erro
  do Live Collab no Output de um dos editores. (Os outros cenários usam o projetinho de teste do kit.)

## Estrutura

```
core/        protocol · session_manager (rede, auth, ordenação) · lan_discovery · text_ot (OT) · scene_model · settings · log
core/merge/  diff3 (Myers + diff3) · text_resource (cenas/recursos por nó) · file_merger · reconcile_plan · sync_store (base)
sync/        scene_tree_sync · property_resource_sync · script_live_sync · file_sync · reconcile (conflitos)
             project_settings_sync · avatar_presence_sync · chat
ui/          main_menu (menu + indicador) · collab_dock · session_dialog · sync_window (conflitos/estado/histórico) · help_dialog
tests/       unit_tests.gd · integration/ (dois editores headless: glc_kit.ps1 no Windows, run_all.sh no Linux/macOS)
```
