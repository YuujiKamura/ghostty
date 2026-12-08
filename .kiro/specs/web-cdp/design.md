# Web preview control design

The pipe validates and queues each call by job ID. The WinUI STA resolves the preview and validates the live CoreWebView2 source before starting the asynchronous call. Polling consumes completed responses from bounded storage. Deckpilot maps CLI actions to sequential calls.
