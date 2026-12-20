"""Shared bounded HTTP header parser for public synthetic listeners."""
from uvicorn.protocols.http.h11_impl import H11Protocol


class PublicProtocol(H11Protocol):
    """Bound the first header before h11 sees it. Public responses close the connection."""

    max_header = 16 * 1024
    header_seconds = 15

    def connection_made(self, transport):
        super().connection_made(transport)
        self.header = bytearray()
        self._header_timer = self.loop.call_later(self.header_seconds, transport.abort)

    def connection_lost(self, exc):
        self._header_timer.cancel()
        super().connection_lost(exc)

    def data_received(self, data):
        if self.header is None:
            return super().data_received(data)
        # Inspect only the remaining header budget. The rest can already be body.
        count = min(len(data), self.max_header - len(self.header))
        self.header.extend(data[:count])
        if b"\r\n\r\n" not in self.header:
            if len(self.header) == self.max_header:
                self.transport.abort()
            return
        self._header_timer.cancel()
        header_chunk = bytes(self.header)
        self.header = None
        super().data_received(header_chunk)
        if count < len(data) and not self.transport.is_closing():
            super().data_received(data[count:])

