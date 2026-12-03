# Mac Computer Use

App de barra de menu do macOS que dá ao Claude Code no terminal controle da tela,
do mouse e do teclado, via MCP local (`http://127.0.0.1:8765/mcp`).

Quem recebe as permissões de Gravação de Tela e Acessibilidade é **este app**, não o terminal.
O Claude Code só conversa com ele por HTTP no localhost, com token.

## Instalar / atualizar

    ./build.sh --install

Assina com o certificado Apple Development, para as permissões sobreviverem aos rebuilds.
Instala em `~/Applications` e abre o app.

Depois libere o app em Ajustes do Sistema > Privacidade e Segurança, nos itens
**Gravação de Tela** e **Acessibilidade**, e reabra o app.

## Ligar no Claude Code

No menu da barra há "Copiar comando para o Claude Code". O comando copiado é:

    claude mcp add --transport http --scope user mac-computer-use http://127.0.0.1:8765/mcp --header "Authorization: Bearer <token>"

O token fica em `~/Library/Application Support/MacComputerUse/config.json`
(onde também dá para trocar a porta).

## Ferramentas (32)

**Ver:** screenshot, screenshot_window, zoom, ocr, list_displays, list_apps, list_windows,
cursor_position, pixel_color, wait_for_screen, capture_sequence, ax_tree.
**Mouse:** click, move_mouse, drag, mouse_down, mouse_up, mouse_move_relative, scroll.
**Teclado:** type_text, key, hold_keys, key_down, key_up, release_all.
**Apps:** open_app, window_action, menu, ax_action.
**Outros:** clipboard_read, clipboard_write, wait.

- Coordenadas: por padrão são os pixels do último screenshot ou screenshot_window.
  `space: "zoom"` usa os pixels do último zoom, e `space: "global"` usa os pontos do macOS.
- Apps nativos: use `ax_tree`/`ax_action` e `menu` (a barra de menu lista os atalhos).
- Interface própria (Blender, Unity, Unreal, Godot, jogos): use `ocr` com `query` para achar e clicar em texto,
  `zoom` para ler painéis pequenos e `window_action move_resize` para fixar o layout.
- Viewport 3D e jogos: `drag` com `button: "middle"` e `modifiers`, `mouse_move_relative`,
  `hold_keys`, `capture_sequence` e `wait_for_screen`.
- Teclas e botões segurados são soltos pela pausa (⌃⌥⌘.), por `release_all` e ao fechar o app.

## Segurança

- Escuta só em 127.0.0.1 e exige token. Requisições com Origin de outro site são recusadas.
- **⌃⌥⌘.** (ponto) pausa e retoma tudo na hora. Também dá pelo menu.
- O ícone fica laranja enquanto o Claude está agindo.
