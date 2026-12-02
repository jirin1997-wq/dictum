# Dictum MCP server

Read-only MCP server nad lokálními přepisy schůzek a statistikami Dictum.
Běží přes stdio, bez závislostí (jen Node 18+). Nic neposílá ven.

## Nástroje

- `list_meetings` — seznam přepisů, nejnovější první.
- `read_meeting` — obsah jednoho přepisu (Markdown).
- `search_meetings` — hledání textu napříč přepisy.
- `get_usage` — denní statistiky (diktování, slova, minuty schůzek).

Čte z `~/Library/Application Support/Dictum/` (`Schuzky/*.md`, `usage.json`).

## Připojení do Claude Desktop

Přidej do `~/Library/Application Support/Claude/claude_desktop_config.json`
(cestu uprav podle toho, kde máš repozitář):

```json
{
  "mcpServers": {
    "dictum": {
      "command": "node",
      "args": ["/path/to/Dictum/mcp/dictum-mcp.mjs"]
    }
  }
}
```

Po restartu Claude Desktop se nástroje objeví v seznamu nástrojů.

## Ruční test

```bash
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | node mcp/dictum-mcp.mjs
```
