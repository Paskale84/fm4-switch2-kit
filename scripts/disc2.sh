#!/usr/bin/env bash
# Optional: unpacks the four content packages of your Disc 2 (a folder or an ISO) for the SD card.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
dl="$base"
fuori="$FM4_KIT/out/disc2-for-SD"
mkdir -p "$fuori"
posti=("$@")
[ ${#posti[@]} -gt 0 ] || { echo "Usage: ./build.sh disc2 <Disc 2 folder or ISO>"; exit 1; }
python3 -I - "$fuori" "${posti[@]}" <<'PY' 2>&1 | tee "$dl/disco2-fm4.txt"
import hashlib, os, re, shutil, struct, sys
from pathlib import Path

BLOCCO = 4096
NOMI = {'4d5309100000000%d' % i for i in range(1, 5)}
FINE = 0xFFFFFF


class Errore(Exception):
    pass


class Pezzo:
    """Un file dentro un altro (il pacchetto dentro la ISO)."""
    def __init__(self, percorso, inizio=0, lungo=None):
        self.f = open(percorso, 'rb', buffering=0)
        self.inizio = inizio
        self.lungo = lungo if lungo is not None else os.path.getsize(percorso)

    def leggi(self, dove, quanti):
        if dove < 0 or dove + quanti > self.lungo:
            raise Errore('il pacchetto e\' troncato')
        self.f.seek(self.inizio + dove)
        parti = []
        while quanti:
            b = self.f.read(quanti)
            if not b:
                raise Errore('il pacchetto e\' troncato')
            parti.append(b)
            quanti -= len(b)
        return b''.join(parti)


def i24(b):
    return b[0] | b[1] << 8 | b[2] << 16


class Pacchetto:
    def __init__(self, p):
        self.p = p
        t = p.leggi(0, 0x971A)
        if t[:4] not in (b'LIVE', b'PIRS', b'CON '):
            raise Errore('non e\' un pacchetto Xbox 360')
        u32 = lambda o: struct.unpack_from('>I', t, o)[0]
        if u32(0x360) != 0x4D530910 or u32(0x344) != 2:
            raise Errore('non e\' un contenuto di Forza Motorsport 4')
        if u32(0x3A9) != 0:
            raise Errore('formato del pacchetto non previsto (SVOD)')
        self.base = (u32(0x340) + BLOCCO - 1) & ~(BLOCCO - 1)
        bandiere = t[0x37B]
        self.per_tavola = 1 if bandiere & 1 else 2
        self.radice_attiva = (bandiere >> 1) & 1
        self.elenco_blocchi = struct.unpack_from('<H', t, 0x37C)[0]
        self.elenco_inizio = i24(t[0x37E:0x381])
        self.totale = u32(0x395)
        self.titolo = t[0x411:0x411 + 256]
        self.licenza = 0
        for i in range(16):
            _, bit, accesa = struct.unpack_from('>QII', t, 0x22C + i * 16)
            if accesa:
                self.licenza |= bit
        self.passo = (170 + self.per_tavola, 28900 + 171 * self.per_tavola)
        self.tavole = {}

    def dove(self, n):
        b, base = n, 170
        for _ in range(3):
            b += (n + base) // base * self.per_tavola
            if n < base:
                break
            base *= 170
        return self.base + b * BLOCCO

    def dove_tavola(self, n, livello):
        v = self.per_tavola
        if livello == 0:
            if n < 170:
                b = 0
            else:
                b = n // 170 * self.passo[0] + (n // 28900 + 1) * v
                if n >= 28900:
                    b += v
        elif livello == 1:
            b = self.passo[0] if n < 28900 else n // 28900 * self.passo[1] + v
        else:
            b = self.passo[1]
        return self.base + b * BLOCCO

    def tavola(self, dove, attiva):
        if dove not in self.tavole:
            self.tavole[dove] = self.p.leggi(dove + (BLOCCO if attiva else 0), BLOCCO)
        return self.tavole[dove]

    def voce(self, n):
        attiva = 0
        if self.per_tavola == 2:
            attiva = self.radice_attiva
            if self.totale > 28900:
                t = self.tavola(self.dove_tavola(n, 2), attiva)
                attiva = t[(n // 28900) % 170 * 24 + 20] >> 6 & 1
            if self.totale > 170:
                t = self.tavola(self.dove_tavola(n, 1), attiva)
                attiva = t[(n // 170) % 170 * 24 + 20] >> 6 & 1
        t = self.tavola(self.dove_tavola(n, 0), attiva)
        o = n % 170 * 24
        return t[o:o + 20], int.from_bytes(t[o + 21:o + 24], 'big')

    def blocchi(self, n, quanti):
        """Legge una catena di blocchi, a tratti contigui, e controlla l'impronta di ognuno."""
        while quanti:
            inizio, impronte, atteso = self.dove(n), [], None
            while quanti and len(impronte) < 256 and self.dove(n) == inizio + len(impronte) * BLOCCO:
                impronta, dopo = self.voce(n)
                impronte.append(impronta)
                quanti -= 1
                n = dopo
                if quanti and n == FINE:
                    raise Errore('un file finisce prima del previsto')
                if not quanti:
                    break
            dati = self.p.leggi(inizio, len(impronte) * BLOCCO)
            for i, impronta in enumerate(impronte):
                b = dati[i * BLOCCO:(i + 1) * BLOCCO]
                if hashlib.sha1(b).digest() != impronta:
                    raise Errore('damaged data: this Disc 2 copy is not good')
            yield dati

    def file(self):
        elenco = b''.join(self.blocchi(self.elenco_inizio, self.elenco_blocchi))
        voci = []
        for blocco in range(self.elenco_blocchi):
            for i in range(64):
                v = elenco[blocco * BLOCCO + i * 64:][:64]
                if not v[0]:
                    break
                nome = v[:v[40] & 0x3F].decode('latin-1')
                if nome in ('.', '..') or re.search(r'[\\/:\x00]', nome):
                    raise Errore('nome di file non valido')
                su = struct.unpack_from('>H', v, 0x32)[0]
                if su != 0xFFFF and su >= len(voci):
                    raise Errore('elenco dei file non valido')
                voci.append(((voci[su][0] if su != 0xFFFF else ()) + (nome,), bool(v[40] & 0x80), i24(v[0x2F:0x32]),
                             struct.unpack_from('>I', v, 0x34)[0]))
        return voci


def apri(nome, p, fuori):
    radice = fuori / '0000000000000000' / '4D530910'
    testata = radice / 'Headers' / '00000002' / (nome + '.header')
    if testata.exists():
        print(f'{nome}: already done')
        return
    pac = Pacchetto(p)
    voci = pac.file()
    byte = sum(v[3] for v in voci if not v[1])
    print(f'{nome}: {sum(not v[1] for v in voci)} file, {byte / 1e6:.0f} MB, license {pac.licenza:08X}', flush=True)
    dest = radice / '00000002' / nome
    dest.mkdir(parents=True, exist_ok=True)
    fatti, detto = 0, 0
    for percorso, cartella, inizio, lungo in voci:
        d = dest.joinpath(*percorso)
        if cartella:
            d.mkdir(parents=True, exist_ok=True)
            continue
        d.parent.mkdir(parents=True, exist_ok=True)
        resta = lungo
        with open(d, 'wb') as f:
            if lungo:
                for dati in pac.blocchi(inizio, (lungo + BLOCCO - 1) // BLOCCO):
                    f.write(dati[:resta])
                    fatti += min(resta, len(dati))
                    resta -= min(resta, len(dati))
                    if byte and fatti * 100 // byte >= detto + 20:
                        detto = fatti * 100 // byte // 20 * 20
                        print(f'  {detto}%', flush=True)
        if d.stat().st_size != lungo:
            raise Errore(f'{d.name} non e\' stato scritto per intero')
    # La testata si scrive per ultima: dice al gioco che il pacchetto e' completo.
    titolo = pac.titolo if pac.titolo[:2] != b'\0\0' else nome.encode('utf-16-be').ljust(256, b'\0')
    t = struct.pack('>II', 1, 2) + titolo + nome.encode().ljust(42, b'\0') + b'\0\0' + bytes(4) + struct.pack('>QI', 0, 0x4D530910) + bytes(4)
    assert len(t) == 0x148
    testata.parent.mkdir(parents=True, exist_ok=True)
    testata.write_bytes(t + (struct.pack('<I', pac.licenza) if pac.licenza else b''))


def dentro_iso(iso):
    """I pacchetti dentro l'immagine del disco."""
    with open(iso, 'rb') as f:
        lungo = os.path.getsize(iso)
        for partenza in (0, 0xFB20, 0x20600, 0x2080000, 0xFD90000):
            f.seek(partenza + 32 * 2048)
            s = f.read(28)
            if s[:20] == b'MICROSOFT*XBOX*MEDIA':
                break
        else:
            return {}
        trovati = {}
        def cartella(settore, byte):
            if not 13 <= byte <= 32 << 20:
                return
            f.seek(partenza + settore * 2048)
            d = f.read(byte)
            coda, visti = [0], set()
            while coda:
                o = coda.pop()
                if o in visti or o + 14 > len(d):
                    continue
                visti.add(o)
                sin, des, sett, quanto, attr, n = struct.unpack_from('<HHIIBB', d, o)
                if sin == 0xFFFF:
                    continue
                nome = d[o + 14:o + 14 + n].decode('latin-1')
                coda += [x * 4 for x in (sin, des) if x]
                if attr & 0x10:
                    cartella(sett, quanto)
                elif nome.lower() in NOMI and partenza + sett * 2048 + quanto <= lungo:
                    trovati[nome.lower()] = Pezzo(iso, partenza + sett * 2048, quanto)
        cartella(*struct.unpack('<II', s[20:28]))
        return trovati


fuori = Path(sys.argv[1])
trovati, viste, god = {}, [], False
for posto in map(Path, sys.argv[2:]):
    tutti = [posto] if posto.is_file() else sorted(p for p in posto.rglob('*') if p.is_file()) if posto.is_dir() else []
    for p in tutti:
        n = p.name.lower()
        if fuori in p.parents:
            continue
        if n in NOMI and n not in trovati:
            trovati[n] = Pezzo(p)
        elif n.endswith('.iso'):
            viste.append(p.name)
            for k, v in dentro_iso(p).items():
                trovati.setdefault(k, v)
        god = god or bool(re.fullmatch(r'data\d{4}', n))
print('Disc 2 packages found:', len(trovati), 'of 4')
if len(trovati) < 4:
    print('ERROR: missing', ', '.join(sorted(NOMI - set(trovati))))
    print('ISO images seen:', ', '.join(viste) or 'none', '| GOD format:', 'yes' if god else 'no')
    print('Folders searched:', ', '.join(sys.argv[2:]))
    sys.exit(1)
serve = sum(p.lungo for p in trovati.values()) + (200 << 20)
fuori.mkdir(parents=True, exist_ok=True)
libero = shutil.disk_usage(fuori).free
if libero < serve and not (fuori / '0000000000000000').exists():
    print(f'ERROR: {serve / 1e9:.1f} GB needed, free: {libero / 1e9:.1f}')
    sys.exit(1)
for nome in sorted(trovati):
    try:
        apri(nome, trovati[nome], fuori)
    except Errore as e:
        print(f'ERROR in {nome}: {e}')
        sys.exit(1)
print('DONE:', fuori)
PY
