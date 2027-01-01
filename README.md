# personal-edge

Single-port edge service: an nginx reverse proxy in front of a
[3x-ui](https://github.com/MHSanaei/3x-ui) panel and its inbounds, packaged
as one Docker image. Everything is served from one port (`PORT`, default
8080): a plain decoy page at `/`, the panel under a secret path, and the
WebSocket and XHTTP inbounds under their own paths.

## Run

```bash
docker build -t personal-edge .
docker run -p 8080:8080 personal-edge
```

Configuration is environment-driven. Set any of `PANEL_USER`, `PANEL_PASS`,
`PANEL_PATH`, `WS_PATH`, and `CLIENT_UUID` to pin them; anything left unset
is generated on first start and printed to the container log. TLS is
expected to be terminated by whatever sits in front of the container.

## License

MIT
