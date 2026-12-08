# Godot Live Collab

Plugin para a **Godot 4.7** que deixa duas ou mais pessoas trabalharem no mesmo projeto ao mesmo tempo, dentro do
editor, como se estivessem numa **pasta compartilhada**: o que um cria ou edita aparece para os outros em tempo real,
nos dois sentidos.

- **Cenas ao vivo:** criar, apagar, renomear, mover e reordenar nós; propriedades; conexões de sinais; scripts
  anexados (com o ícone na árvore); cenas instanciadas; a cena é marcada como modificada para todos.
- **Scripts ao vivo:** várias pessoas digitando no mesmo script (inclusive no mesmo ponto), com o cursor e a seleção
  de cada um aparecendo em cor.
- **Pasta compartilhada:** arquivos e pastas (inclusive vazias) criados, editados, movidos ou apagados chegam aos outros
  em menos de um segundo, com backup do que for sobrescrito.
- **Trabalhar separado e juntar depois:** ao entrar de novo, mesclagem em 3 vias contra a última versão em comum —
  cenas por nó/propriedade, scripts e textos por linha, Project Settings por configuração. O que conflita fica
  retido para você decidir (janela de conflitos); nada é sobrescrito sem backup, e o histórico desfaz decisões.
- **Project Settings**, **chat** (público e privado), **presença** (ponteiro no 2D, câmera no 3D, seleção) e
  **descoberta automática** da sessão na rede.
- Menu **Live Collab** na barra do editor e indicador de estado na barra de ferramentas; tela de estado da
  sincronização por arquivo; **passar o host** para outra pessoa sem encerrar a sessão de ninguém.
- **Só rede local** (LAN) ou VPN que simula LAN, como o **Radmin VPN**. Senha com autenticação nos dois sentidos
  (o conteúdo não é criptografado).
- Até **16 colegas** conectados ao host na mesma sessão (os testes automatizados usam dois editores).

## Novidades da 3.2

- **Mesclagem do trabalho feito separado:** quem trabalhou offline ou em outra sessão entra de novo e os dois lados
  são combinados em 3 vias (cenas `.tscn`/`.tres` por nó e propriedade, scripts e textos por linha, Project Settings
  por configuração). Edições do mesmo arquivo salvas ao mesmo tempo também são mescladas, sem perder nenhuma.
- **Janela de conflitos, estado e histórico:** o que conflita fica retido até você decidir (manter a sua, usar a do
  host, aplicar a mesclagem ou editar à mão); a aba *Estado* mostra cada arquivo baixando/enviando; o histórico
  restaura qualquer cópia anterior.
- **Menu Live Collab** na barra do editor, indicador de estado na barra de ferramentas e guia de primeira utilização.
- **Chat** público e privado, com histórico para quem entra depois e links para arquivos `res://`.
- **Passar o host** para outra pessoa sem derrubar a sessão (troca em duas etapas, cancelada se a pessoa não
  confirmar).
- **Arquivos grandes** com hash numa thread separada, envio em fluxo e gravação incremental, sem travar o editor.
- **Logs** com níveis em `res://.godot/glc/logs/` e *Copiar diagnóstico* para relatar problemas.
- Correções encontradas testando com projetos de jogo reais (entrada com projeto vazio, cenas que dependem de
  scripts ainda não recebidos, destaque de seleção no dock da Cena).

## Instalação

1. Copie a pasta [`addons/godot_live_collab`](addons/godot_live_collab) para a pasta `addons/` do seu projeto
   (todos precisam da **mesma versão**).
2. *Projeto → Configurações do Projeto → Plugins* → ative **Godot Live Collab**.
3. Menu **Live Collab**: um escolhe **Hospedar sessão…**, os outros **Entrar em sessão…** e escolhem a sessão na
   lista (ou digitam o IP).

O guia completo (rede, Radmin VPN, firewall, limitações, solução de problemas) está em
[`addons/godot_live_collab/README.md`](addons/godot_live_collab/README.md).

## Este repositório

É um projeto Godot comum com o plugin em `addons/godot_live_collab` e uma cena simples para experimentar.

- **Testes unitários:** `godot --headless --path . -s res://addons/godot_live_collab/tests/unit_tests.gd`
- **Testes de integração** (dois editores conversando de verdade): `addons/godot_live_collab/tests/integration/`
  (`glc_kit.ps1` no Windows, `run_all.sh` no Linux/macOS). O kit também roda com uma **cópia** de um projeto seu
  (`-HostProject`), sem tocar no original.
- Situação da 3.2: 43 testes unitários e os 26 cenários de integração do conjunto padrão aprovados (Godot 4.7.2,
  Windows 11).
