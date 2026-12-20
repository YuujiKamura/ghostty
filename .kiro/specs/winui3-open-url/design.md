Keep core modifier and OSC 8 handling. Extend the WinUI3 default matcher for drive paths. Percent-decode local drive URLs once as UTF-8, convert to UTF-16 and launch via ShellExecuteW on the existing worker.
Skip filesystem resolution of colon-bearing Windows links in core before dispatch. A Ctrl+Click reproduced OBJECT_NAME_INVALID in faccessatW before the runtime received the URL.
