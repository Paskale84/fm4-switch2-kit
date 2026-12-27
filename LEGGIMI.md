# Forza Motorsport 4 per Nintendo Switch 2 (kit di compilazione)

Con questo kit ognuno crea il gioco **dalla propria copia**. Dentro non c'è niente del gioco.
Le istruzioni complete sono in [README.md](README.md) (in inglese); qui c'è il riassunto.

**Si condivide solo il kit.** Non si condividono `fm4nx.nro`, `deko3d_glsl.bin`, `fh1_shaders.nfsspv` e `game_root`:
contengono codice e dati del gioco.

1. Installa gli strumenti (README, punto 1) e metti `drako3d` e `uam2rt` nella cartella `work` (punto 2).
2. Usa il Disco 1 versione 1.0 USA (Title ID `4D530910`, media ID `26FF1101`). Le versioni Rev 1 non vanno bene.
3. Copia `config.example.sh` in `config.sh` e scrivi dove sta il Disco 1.
4. `chmod +x build.sh`, poi `./build.sh check`: dice se manca qualcosa.
5. `./build.sh all`: crea tutto in `out/sdmc`.
6. Copia il contenuto di `out/sdmc` sulla SD e i file del Disco 1 in `switch/fm4-nx/game_root`.
7. Dopo il primo avvio copia la cartella `captures` della SD accanto a `build.sh` ed esegui `./build.sh shaders-extra`.
8. Facoltativo: `./build.sh disc2 <ISO del Disco 2>`, poi copia il contenuto di `out/disc2-for-SD` in `switch/fm4-nx/fm4nx/`.

La catena completa non è ancora stata provata da zero su un secondo PC.
