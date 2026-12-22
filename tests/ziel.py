"""Wegwerf-Webserver fuer den Integrationstest.

/takt und /einmal antworten 200, /kopf verlangt die Kopfzeile
X-Cron-Secret mit dem Wert 'geheim' (wie es z. B. der Cron-Endpunkt des
Hengstverzeichnis-Frameworks tut), alles andere ist 404. Jede Anfrage
landet im Log (stderr) — darauf wartet der Test.
"""
from http.server import BaseHTTPRequestHandler, HTTPServer


class Ziel(BaseHTTPRequestHandler):
    def do_GET(self):
        pfad = self.path.split("?")[0]
        if pfad == "/weiter":
            self.send_response(302)
            self.send_header("Location", "/sekundaer")
            self.end_headers()
            return
        # Weiterleitung auf denselben Host (wird befolgt) und auf einen
        # anderen Host (Alias "anderer" desselben Servers, wird nicht befolgt).
        if pfad == "/selbst":
            self.send_response(302)
            self.send_header("Location", "/selbst-ziel")
            self.end_headers()
            return
        if pfad == "/fremd":
            self.send_response(302)
            self.send_header("Location", "http://anderer/fremd-ziel")
            self.end_headers()
            return
        if pfad == "/kopf":
            if self.headers.get("X-Cron-Secret") == "geheim":
                self.send_response(200)
            else:
                self.send_response(403)
        elif pfad == "/dienst-weg":
            # Serverfehler: darf nicht wiederholt werden.
            self.send_response(503)
        elif pfad in ("/takt", "/einmal", "/sekundaer", "/selbst-ziel", "/fremd-ziel"):
            self.send_response(200)
        else:
            self.send_response(404)
        self.end_headers()
        self.wfile.write(b"ok\n")


HTTPServer(("", 80), Ziel).serve_forever()
