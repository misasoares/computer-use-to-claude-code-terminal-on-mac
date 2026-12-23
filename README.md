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

## Ferramentas (36)

**Ver:** screenshot, screenshot_window, zoom, ocr, list_displays, list_apps, list_windows,
cursor_position, pixel_color, wait_for, wait_for_screen, capture_sequence, ax_tree.
**Vários passos:** batch.
**Mouse:** click_text, click, move_mouse, drag, mouse_down, mouse_up, mouse_move_relative, scroll.
**Teclado:** type_text, paste_text, key, hold_keys, key_down, key_up, release_all.
**Apps:** open_app, window_action, menu, ax_action.
**Outros:** clipboard_read, clipboard_write, wait.

- Menos idas e voltas: `batch` roda vários passos numa chamada e para no primeiro erro. `click_text` clica pelo nome.
  As ações esperam a tela assentar e já devolvem o screenshot (`screenshot_after: false` desliga).
- `wait_for` volta assim que um texto ou janela aparece ou some; `wait` fica como último recurso.
- Cada sessão do Claude Code tem suas próprias coordenadas, e as ações de sessões diferentes entram uma por vez.
- Clique depois de `screenshot_window`: a janela é trazida para frente, e o clique é recusado se outro app a cobrir.
- Coordenadas: por padrão são os pixels do último screenshot ou screenshot_window.
  `space: "zoom"` usa os pixels do último zoom, e `space: "global"` usa os pontos do macOS.
- Apps nativos: use `ax_tree`/`ax_action` e `menu` (a barra de menu lista os atalhos).
- Interface própria (Blender, Unity, Unreal, Godot, jogos): use `ocr` com `query` para achar e clicar em texto,
  `zoom` para ler painéis pequenos e `window_action move_resize` para fixar o layout.
- Viewport 3D e jogos: `drag` com `button: "middle"` e `modifiers`, `mouse_move_relative`,
  `hold_keys`, `capture_sequence` e `wait_for_screen`.
- Teclas e botões segurados são soltos pela pausa (⌃⌥⌘.), por `release_all` e ao fechar o app.

## Configuração e medição

- `"image_resolution": "high"` no `config.json` manda screenshots maiores. Só para Claude 4.7 em diante: modelos
  anteriores reduzem a imagem e os cliques desviam. O padrão serve para todos e gasta menos tokens.
- `scripts/metricas.py [dias]` resume o tempo por ferramenta. O registro (`metrics.jsonl`, na mesma pasta do
  `config.json`) guarda só nome, duração e resultado, nunca textos ou imagens.

## Desenvolvimento

    swift test
    MCU_PORT=8766 .build/release/MacComputerUse   # instância de teste ao lado da instalada

## Segurança

- Escuta só em 127.0.0.1 e exige token. Requisições com Origin de outro site são recusadas.
- **⌃⌥⌘.** (ponto) pausa e retoma tudo na hora, inclusive no meio de um arrasto, digitação ou batch. Também dá pelo menu.
- O ícone fica laranja enquanto o Claude está agindo.
