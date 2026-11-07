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
- **Project Settings**, **presença** (ponteiro no 2D, câmera no 3D, seleção) e **descoberta automática** da sessão na
  rede.
- **Só rede local** (LAN) ou VPN que simula LAN, como o **Radmin VPN**. Senha com autenticação nos dois sentidos.

## Instalação

1. Copie a pasta [`addons/godot_live_collab`](addons/godot_live_collab) para a pasta `addons/` do seu projeto
   (todos precisam da **mesma versão**).
2. *Projeto → Configurações do Projeto → Plugins* → ative **Godot Live Collab**.
3. Use o painel **Live Collab**: um **Hospeda**, os outros escolhem a sessão na lista (ou digitam o IP) e **Entram**.

O guia completo (rede, Radmin VPN, firewall, limitações, solução de problemas) está em
[`addons/godot_live_collab/README.md`](addons/godot_live_collab/README.md).

## Este repositório

É um projeto Godot comum com o plugin em `addons/godot_live_collab` e uma cena simples para experimentar.

- **Testes unitários:** `godot --headless --path . -s res://addons/godot_live_collab/tests/unit_tests.gd`
- **Testes de integração** (dois editores conversando de verdade): `addons/godot_live_collab/tests/integration/`
  (`glc_kit.ps1` no Windows, `run_all.sh` no Linux/macOS).
