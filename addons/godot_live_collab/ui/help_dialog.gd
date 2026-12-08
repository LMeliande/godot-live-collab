@tool
class_name GLCHelpDialog
extends AcceptDialog
## "Live Collab ▸ Ajuda": a short guide (also shown once as the welcome) and a diagnostics report that can
## be pasted into a bug report (no passwords, no file contents).

## func() -> String : extra diagnostic lines from the plugin (session, files, conflicts)
var diagnostics: Callable = Callable()

var _text: RichTextLabel

const GUIDE := """[b]Começo rápido[/b]
1. Quem hospeda: [b]Live Collab ▸ Hospedar sessão…[/b] e passe o IP que aparece para os colegas.
2. Quem entra: [b]Live Collab ▸ Entrar em sessão…[/b] — a sessão aparece na lista (mesma rede ou Radmin VPN) ou digite o IP.
3. Pronto: cenas, scripts, arquivos e configurações do projeto ficam sincronizados ao vivo. O ponto colorido na barra do editor mostra o estado.

[b]Trabalhar separado e juntar depois[/b]
Cada máquina guarda o último estado que combinou com a sessão. Ao entrar de novo:
• mudou só de um lado → vai para o outro lado;
• mudou dos dois lados → mesclagem em 3 vias (cenas por nó/propriedade, scripts e textos por linha); sem conflito ela é aplicada sozinha;
• mudanças conflitantes, apagado × alterado, binários diferentes → [b]Live Collab ▸ Conflitos[/b]: manter a sua, usar a do host, aplicar a mesclagem, editar à mão ou decidir depois.
• configurações do projeto mudadas dos dois lados → a sessão usa a do host e a sua fica como decisão pendente (⚙) na mesma janela.
Nada é sobrescrito sem uma cópia em [code]res://.glc_backup/[/code]; o [b]Histórico[/b] desfaz qualquer decisão e o [b]Estado da sincronização[/b] mostra o que ainda está indo ou vindo.

[b]Trocar o host[/b]
O host pode passar a sessão para outra pessoa: [b]Live Collab ▸ Passar o host para[/b]. Todos salvam, a pessoa abre a sessão na mesma porta e senha e os demais reconectam a ela em alguns segundos.

[b]Rede[/b]
Somente rede local / VPN (LAN, Radmin VPN, Hamachi, ZeroTier). O host precisa liberar a porta UDP da sessão (padrão 24680) no firewall; a descoberta automática usa UDP 24679 só na rede local. Use uma senha: ela autentica quem entra (HMAC), mas o conteúdo não é criptografado — não use em redes não confiáveis.

[b]Problemas comuns[/b]
• Não aparece na lista: confira se estão na mesma rede/VPN e o firewall; digite o IP manualmente.
• "versão diferente do plugin": todos precisam da mesma versão do Live Collab.
• Algo estranho numa cena: Live Collab ▸ Forçar ressincronização.
• Para relatar um problema: clique em [b]Copiar diagnóstico[/b] e cole no relato."""

func _init() -> void:
	title = "Live Collab — Ajuda"
	ok_button_text = "Fechar"
	min_size = Vector2i(640, 520)
	var box := VBoxContainer.new()
	add_child(box)
	_text = RichTextLabel.new()
	_text.bbcode_enabled = true
	_text.selection_enabled = true
	_text.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_text.custom_minimum_size = Vector2(600, 420)
	_text.text = GUIDE
	box.add_child(_text)
	var row := HBoxContainer.new()
	box.add_child(row)
	var copy := Button.new()
	copy.text = "Copiar diagnóstico"
	copy.tooltip_text = "Versões, estado da sessão e as últimas linhas do log do Live Collab (sem senhas nem conteúdo de arquivos)."
	copy.pressed.connect(func():
		DisplayServer.clipboard_set(report())
		copy.text = "Copiado!")
	row.add_child(copy)
	var logs := Button.new()
	logs.text = "Abrir pasta de logs"
	logs.pressed.connect(func():
		var dir := ProjectSettings.globalize_path(GLCLog.LOG_DIR)
		DirAccess.make_dir_recursive_absolute(dir)
		OS.shell_open(dir))
	row.add_child(logs)

func report() -> String:
	var lines := PackedStringArray()
	lines.append("Godot Live Collab — diagnóstico")
	lines.append("Godot %s · %s · protocolo %d" % [Engine.get_version_info().get("string", "?"), OS.get_name(), GLCProtocol.VERSION])
	if diagnostics.is_valid():
		lines.append(String(diagnostics.call()))
	lines.append("--- log ---")
	lines.append(GLCLog.history_text(300))
	return "\n".join(lines)
