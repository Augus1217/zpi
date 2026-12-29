# Accessibility in Zpi

Our goal is to make the core workflow usable with a keyboard and to offer readable text output for people who find a live terminal display difficult to follow.

## Choose a terminal mode

- Run `zpi --tui-mode regular` to keep output in your terminal's scrollback. Use `/hotkeys` for keyboard shortcuts.
- In fullscreen mode, press Ctrl-F to search the transcript. Use the arrow keys to navigate menus and Esc to dismiss them. Typing a command such as `/thinking high` directly can avoid a menu.
- For a single response, run `zpi --no-tools -p "Explain Zig error unions"`. Redirect stdout to a file to read it at your own pace.
- An editor with [ACP support](https://agentclientprotocol.com/) can host Zpi through `zpi --mode acp` and provide its own navigation and display controls.

## Known limitations

Screen readers can announce repeated text as streaming output changes. Fullscreen redraws, color contrast, character width and key combinations depend on the terminal and its settings. We have not verified every terminal and assistive technology combination. The [platform notes](docs/spec/windows-and-web.md) describe current Windows limitations.

## Report a barrier

Open a [bug report](https://github.com/syuchua/zpi/issues/new?template=bug_report.yml) in English or Chinese. Describe what you tried, what you expected to read or hear, and what happened. Include the terminal or editor, OS, Zpi version and relevant assistive technology if you are comfortable sharing them. A text description is enough. Please remove private information from examples.
