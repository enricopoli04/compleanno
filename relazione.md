# Relazione progetto di Secure Coding

**Evento App, messa in sicurezza di un'applicazione generata da un LLM**
Laboratorio di Sicurezza dei Sistemi e Privacy, A.A. 2025/2026

aurora.loprino@studio.unibo.it

Nei titoli, la sigla **(A)** indica le parti realizzate da Aurora. Le parti senza sigla sono la baseline.

---

## Introduzione

### Dominio applicativo

Evento App è un'applicazione web che serve a organizzare la partecipazione a un evento. È nata per un compleanno, ma funziona per qualsiasi evento con una lista di invitati. Gli utenti si registrano e indicano se parteciperanno. Chi partecipa può poi organizzare i pasaggi in auto: può offrire la propria macchina indicando quanti posti ha, oppure può salire sulla macchina di un altro partecipante.

Ogni utente può anche lasciare una breve nota testuale, che viene mostrata a tutti gli altri partecipanti. Infine, un pannello di amministrazione permette agli amministratori di gestire utenti e macchine.

L'applicazione era già funzionante, ma non era stata scritta pensando alla sicurezza. Le funzionalità che mancavano rispetto ai requisiti minimi della traccia, cioè i ruoli e un campo di testo libero, sono state generate con un LLM e aggiunte prima di qualsiasi intervento di hardening.

### Funzionalità del prototipo

L'utente può registrarsi e fare login con username e password. Dopo il login può rispondere alla domanda sulla partecipazione con Sì oppure No (all'inizio la risposta è "non risposto") e può cambiare idea in qualsiasi momento. La lista dei partecipanti è divisa tra chi ha risposto Sì e chi ha risposto No.

Ogni utente può scrivere una nota libera di al massimo 200 caratteri, visibile a tutti gli utenti autenticati.

Per quanto riguarda le macchine, un utente può offrire un passaggio con un certo numero di posti, salire e scendere dalle macchine degli altri, modificare il numero di posti della propria macchina ed eliminarla. Se un utente cambia la propria risposta in "No", viene tolto automaticamente da tutte le macchine, sia come conducente sia come passeggero.

Il pannello di amministrazione contiene l'elenco degli utenti e permette di modificare la partecipazione di qualsiasi utente, eliminare utenti, modificare ed eliminare qualsiasi macchina. Un utente diventa amministratore se il suo username è elencato nella variabile d'ambiente `ADMIN_USERNAMES`.

### Stack tecnologico

| Livello | Tecnologia |
|---|---|
| Frontend | Vue 3, TypeScript, Vite, Pinia, Vue Router |
| Backend | Node.js, Express 4, TypeScript |
| Database | MongoDB Atlas tramite Mongoose |
| Autenticazione | JWT firmati con HS256 (`jsonwebtoken` 9), password con `bcryptjs` (cost 12) |
| Librerie di sicurezza aggiunte | `zod`, `helmet`, `express-rate-limit`, `hpp` |

### Metodo di lavoro

Nel codice messo in sicurezza le righe originali non sono state cancellate, ma lasciate commentate (`//`) direttamente sopra il codice nuovo. In questo modo, aprendo un file, si vedono nello stesso punto la versione prima e la versione dopo l'intervento.

Le vulnerabilità sono classificate secondo l'OWASP Top 10. Per ogni problema la relazione presenta prima il codice vulnerabile della baseline, poi la correzione adottata e infine, quando presente, il modo in cui la correzione è stata verificata.

---

## Vulnerabilità trovate e correzioni

### NoSQL injection (A03) (A)

**Problema.** Le rotte `/login` e `/signup` prendevano `username` dal corpo della richiesta e lo passavano direttamente a Mongoose, senza controllare che fosse davvero una stringa. Il corpo della richiesta è JSON, quindi un attaccante può inviare al posto di una stringa un oggetto che contiene un operatore di MongoDB:

```typescript
// server/src/routes/auth.ts, baseline
const { username, password } = req.body;
if (!username || !password) { ... } // {"$gt": ""} è un oggetto, quindi è "truthy" e il controllo passa
if (username.length < 3) { ... } // su un oggetto .length è undefined, e undefined < 3 è false: passa
const user = await User.findOne({ username }); // a MongoDB arriva {"username": {"$gt": ""}}
```

Con il corpo `{"username": {"$gt": ""}, "password": "..."}` la query diventa "trova un utente il cui username è maggiore della stringa vuota", condizione vera per qualsiasi utente, e quindi restituisce il primo utente della collezione. Usando invece l'operatore `$regex`, un attaccante può scegliere l'account da colpire indicando un prefisso dello username e poi provare password all'infinito, visto che nella baseline mancava anche il rate limiting. Lo stesso schema, cioè input non tipizzato inserito direttamente nella query, era presente in tutte le rotte che leggevano `req.body` o `req.params`.

**Prima barriera validazione con Zod.** Ogni input viene controllato con uno schema Zod prima di arrivare al database (i dettagli sono nella sezione "Validazione degli input"). `z.string()` rifiuta qualsiasi valore che non sia una stringa, quindi l'oggetto `{"$gt": ""}` viene respinto con un errore 400 e la query non viene mai eseguita.

```typescript
// PRIMA
const { username, password } = req.body;
if (!username || !password) { ... }
if (username.length < 3) { ... }
if (password.length < 6) { ... }

// DOPO
const parsed = AuthSchema.safeParse(req.body);
if (!parsed.success) {
  res.status(400).json({ error: 'Input non valido' }); // nel login il messaggio è 'Credenziali non valide'
  return;
}
const { username, password } = parsed.data;
```

**Seconda barriera `sanitizeFilter`.**

```typescript
// server/src/index.ts, DOPO
mongoose.set('sanitizeFilter', true);
```

Con questa opzione Mongoose racchiude in un operatore `$eq` ogni oggetto che compare come valore dentro un filtro. Il filtro `{"username": {"$gt": ""}}` diventa quindi `{"username": {"$eq": {"$gt": ""}}}`, che significa "username uguale all'oggetto `{"$gt": ""}`" e non trova nessun documento. Questa difesa è indipendente da Zod, quindi se in futuro qualcuno aggiungesse una rotta dimenticandosi lo schema di validazione, gli operatori iniettati verrebbero comunque neutralizzati.

Vale la pena precisare che Mongoose è un ODM (Object Document Mapper), ovvero costruisce le query come oggetti strutturati e non concatena mai stringhe. Per questo motivo è l'equivalente, delle query parametrizzate che la traccia richiede per i database SQL.

`sanitizeFilter` non è in grado di distinguere un operatore inviato da un attaccante da un operatore scritto nel codice. La query di `GET /api/event/attendees`, cioè `{ attending: { $ne: null } }` ("tutti quelli che hanno risposto"), veniva riscritta in `{ attending: { $eq: { $ne: null } } }` e non restituiva più nessun documento, quindi la lista dei partecipanti risultava vuota. Inoltre `sanitizeFilter` rifiuta del tutto l'operatore `$expr`, che serve per il join atomico descritto della race condition. La soluzione è stata marcare con `mongoose.trusted()` soltanto gli operatori scritti nel codice. Tutto ciò che arriva dalla richiesta continua invece a essere sanificato.

```typescript
// PRIMA
const users = await User.find({ attending: { $ne: null } })

// DOPO
const users = await User.find({ attending: mongoose.trusted({ $ne: null }) })
```

E' stato controllato il comportamento di `sanitizeFilter` sui tre casi possibili.

| Filtro | Risultato dopo la sanificazione |
|---|---|
| `{ attending: { $ne: null } }` (scritto da noi, versione vecchia) | `{ attending: { $eq: { $ne: null } } }`, nessun risultato |
| `{ attending: trusted({ $ne: null }) }` (scritto da noi, versione nuova) | `{ attending: { $ne: null } }`, funziona correttamente |
| `{ username: { $gt: "" } }` (inviato da un attaccante) | `{ username: { $eq: { $gt: "" } } }`, neutralizzato |

Nei test automatici il payload `{"$gt": ""}` inviato a signup, login e attendance restituisce sempre 400.

### Validazione degli input assente o debole (A03, A04) (A)

**Problema.** Oltre alla NoSQL injection, molte rotte accettavano valori di tipo sbagliato o fuori intervallo. Quando questi valori arrivavano a Mongoose, la validazione del modello o la conversione di tipo fallivano e l'errore veniva restituito al client come 500, cioè come un errore interno del server, invece che come 400 (errore del client).

| Dove | Codice baseline | Problema |
|---|---|---|
| `POST /api/event/cars` | `seats: seats \|\| 4` | L'operatore `\|\|` sostituisce qualsiasi valore "falsy" con 4, quindi un valore `0` diventava 4. Valori come `100` o `"abc"` arrivavano a Mongoose e causavano un errore restituito come 500. |
| `PUT /api/event/cars/:id`, `PUT /api/admin/cars/:id` | `if (req.body.seats) { car.seats = req.body.seats }` | Non c'era nessun controllo di tipo né di intervallo. Il valore `0` veniva ignorato in silenzio e i valori fuori intervallo producevano un 500. |
| Tutte le rotte con `:id` | `Car.findById(req.params.id)` | Un id non valido (per esempio `notanid`) faceva generare a Mongoose una `CastError`, restituita come 500 invece che come 400. |
| `PUT /api/event/note` | `typeof note !== 'string' \|\| note.length > 200` | Il controllo era corretto, ma manuale e diverso da quello delle altre rotte. |
| `PUT /api/event/attendance` | `['yes','no',null].includes(attending)` | Anche qui il controllo era corretto, ma manuale e non uniforme. |
| `/signup` | username di almeno 3 caratteri, senza vincoli sui caratteri ammessi | Mancava una allow-list: erano accettati spazi, simboli e caratteri unicode. |

**Soluzione.** Ogni corpo di richiesta e ogni parametro di rotta viene ora validato con uno schema Zod prima di qualsiasi accesso al database. Uno schema descrive esattamente la forma che l'input deve avere, quindi funziona come una allow-list, tutto ciò che non è previsto viene rifiutato. In caso di errore la risposta è sempre 400, il database non viene toccato e al client non arrivano dettagli interni.

```typescript
// server/src/routes/auth.ts
const AuthSchema = z.object({
  username: z.string().regex(/^[a-zA-Z0-9_]{3,30}$/),
  password: z.string().min(8).max(72),
});

// server/src/routes/event.ts (e admin.ts per Attendance, Seats e Id)
const AttendanceSchema = z.object({ attending: z.enum(['yes', 'no']).nullable() });
const NoteSchema = z.object({ note: z.string().max(200) });
const SeatsSchema = z.object({ seats: z.number().int().min(1).max(20) });
const IdSchema = z.string().regex(/^[a-f\d]{24}$/i);
```

La regex dello username ammette soltanto lettere, cifre e underscore, con una lunghezza da 3 a 30 caratteri. `IdSchema` accetta solo stringhe di 24 caratteri esadecimali, che è il formato di un ObjectId di MongoDB.

**Creazione di una macchina, prima e dopo.**

```typescript
// PRIMA
const { seats } = req.body;
const car = await Car.create({ driverUsername: req.username, seats: seats || 4, passengers: [] });

// DOPO
const parsed = SeatsSchema.safeParse(req.body);
if (!parsed.success) {
  res.status(400).json({ error: 'Numero di posti non valido (1-20)' });
  return;
}
const { seats } = parsed.data;
```

**Modifica dei posti, prima e dopo** (in `event.ts` e in `admin.ts`).

```typescript
// PRIMA
if (req.body.seats) {
  if (req.body.seats < car.passengers.length) { ... }
  car.seats = req.body.seats;
}

// DOPO
const parsed = SeatsSchema.safeParse(req.body); // eseguito prima del findById
if (!parsed.success) { res.status(400)...; return; }
...
if (parsed.data.seats < car.passengers.length) { res.status(400)...; return; }
car.seats = parsed.data.seats;
```

**Parametri `:id`, dopo.**

```typescript
if (!IdSchema.safeParse(req.params.id).success) {
  res.status(400).json({ error: 'ID non valido' });
  return;
}
```

Questo controllo è applicato a `DELETE /api/event/cars/:id`, `POST /api/event/cars/:id/join`, `POST /api/event/cars/:id/leave`, `PUT /api/event/cars/:id`, `PUT /api/admin/users/:id/attendance`, `DELETE /api/admin/users/:id`, `PUT /api/admin/cars/:id` e `DELETE /api/admin/cars/:id`.

**Partecipazione e nota, prima e dopo.**

```typescript
// PRIMA
const { attending } = req.body;
if (!['yes', 'no', null].includes(attending)) { ... }

const { note } = req.body;
if (typeof note !== 'string' || note.length > 200) { ... }

// DOPO
const parsed = AttendanceSchema.safeParse(req.body);
const parsed = NoteSchema.safeParse(req.body);
```

In questi due casi i controlli originali erano già corretti. Sono stati sostituiti comunque per rendere la validazione uniforme e dichiarativa su tutte le rotte. 

**Seconda barriera nel modello.** Il modello Mongoose replica gli stessi vincoli, così che anche una scrittura che non passasse da Zod verrebbe bloccata. La lunghezza minima della password è passata da 6 a 8 (`minlength`), `seats` ha minimo 1 e massimo 20, `note` ha `maxlength` 200, `username` ha lunghezza da 3 a 30. Anche il placeholder del form di registrazione nel client è stato aggiornato a "Min. 8 caratteri", per coerenza con la nuova regola.

**Verifica.** I test automatici controllano che `seats` uguale a 0, 21, -1, 100 e `"4"` (stringa) restituisca 400, che `notanid` restituisca 400 su tutte le rotte delle macchine e che una nota di 201 caratteri venga rifiutata.

### Cross-Site Scripting (A03) (A)

**Problema.** La nota dell'utente è un campo di testo libero che viene mostrato a tutti gli altri partecipanti. È quindi il classico vettore di un XSS memorizzato (stored XSS): un attaccante salva nella nota del codice HTML o JavaScript, e quel codice viene eseguito nel browser di chiunque apra la lista dei partecipanti.

Nella baseline il server salvava la nota così com'era, senza nessuna trasformazione. Questo di per sé andava anche bene, perché la codifica va fatta in output, cioè nel punto in cui il testo viene inserito nella pagina, e non in input. Il client mostrava la nota con l'interpolazione di Vue `{{ a.note }}`, che effettua già l'escaping HTML, e `v-html` non era usato da nessuna parte. La baseline quindi non era vulnerabile in modo diretto, ma mancava completamente la Content Security Policy.

**Soluzioni.**

La prima è la **codifica contestuale in output**. La nota viene sempre resa con `{{ a.note }}` in `AttendancePage.vue`. Vue converte i caratteri `<`, `>`, `&` e `"` nelle corrispondenti entità HTML, quindi un payload come `<img src=x onerror=alert(1)>` viene mostrato come semplice testo e non viene interpretato come un elemento. In tutto il client non c'è nessun `v-html`, che è l'unico modo in Vue per inserire HTML non codificato.

La seconda è la **validazione in ingresso**. La nota deve essere una stringa di al massimo 200 caratteri e prima del salvataggio le viene applicato `trim()`, che toglie gli spazi iniziali e finali. Non viene fatta codifica HTML lato server.

La terza è l'**allow-list sugli username**. La regex `^[a-zA-Z0-9_]{3,30}$` impedisce fin dall'inizio la presenza di caratteri HTML negli username, che sono anch'essi mostrati agli altri utenti.

La quarta è la **CSP sulle risposte dell'API**. `helmet()` aggiunge alle risposte del server Express una Content Security Policy restrittiva (`default-src 'self'`, `script-src 'self'`, `object-src 'none'`, `frame-ancestors 'self'` e altre direttive). Va però detto che l'API restituisce JSON e non pagine HTML, quindi questa CSP protegge poco l'interfaccia vera e propria.

La quinta, e la più importante, è la **CSP sul frontend**. La pagina dell'applicazione (la SPA) è servita da Vite e non da Express, quindi la CSP di helmet non la copriva. E' stato scritto un piccolo plugin in `client/vite.config.ts` che inserisce la policy come tag `<meta http-equiv="Content-Security-Policy">` all'inizio di `index.html`, sia in sviluppo sia nella build finale:

```typescript
// client/vite.config.ts
const policy = [
  "default-src 'self'",
  "script-src 'self'",
  "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
  "font-src 'self' https://fonts.gstatic.com",
  `connect-src 'self' ${apiOrigin}`.trim(),
  "img-src 'self' data:",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'self'",
].join('; ');
```

La direttiva chiave è `script-src 'self'` senza `'unsafe-inline'`. Significa che il browser esegue soltanto script caricati come file dal nostro stesso dominio. Anche se un payload riuscisse a entrare nel DOM aggirando Vue, uno script inline o un gestore di eventi come `onerror=` non verrebbe eseguito. E' stato verificato che la build contenga un solo `<script type="module" src="/assets/…">` esterno e nessuno script inline, quindi la policy non rompe l'applicazione.

La direttiva `style-src 'unsafe-inline'` è invece un compromesso. I template usano attributi `style="..."` e senza questa eccezione, la grafica non verrebbe applicata. Uno stile inline non permette di eseguire codice, quindì il rischio è basso.

La direttiva `connect-src` stabilisce verso quali indirizzi il codice JavaScript può fare richieste. Include l'origine di `VITE_API_URL` solo se questa variabile è impostata, altrimenti consente esclusivamente `'self'`, cioè le richieste a `/api` che passano dal proxy di Vite.

**Verifica.** Il test automatico salva la nota `<img src=x onerror=alert(1)>` e controlla che l'API la restituisca come stringa JSON identica. Nel browser e' stato verificato che la nota apparisse come testo e che la CSP blocchi un'iniezione fatta a mano dalla console.

### Configurazione insicura del server (A05) (A)

**Problema.**

```typescript
// server/src/index.ts, baseline
app.use(cors({ origin: process.env.FRONTEND_URL || '*' })); // fallback wildcard
app.use(express.json()); // nessun limite sul body
// nessun helmet e nessun gestore centrale degli errori
```

Il server non inviava nessun header di sicurezza. Mancavano CSP, HSTS, `X-Frame-Options` e `X-Content-Type-Options`. Inoltre esponeva l'header `X-Powered-By: Express`, che rivela ad un attaccante quale tecnologia viene usata.

La configurazione CORS aveva un fallback `'*'`. CORS è il meccanismo con cui il server dice al browser quali altri siti possono leggere le sue risposte. Se la variabile `FRONTEND_URL` non era impostata, il server rispondeva con il carattere jolly `*`, permettendo così a qualsiasi sito web di leggere le risposte dell'API.

Il corpo JSON delle richieste non aveva un limite di dimensione, quindi un attaccante poteva inviare payload enormi e far consumare al server memoria e tempo di CPU per analizzarli, con un rischio di denial of service.

Infine, tra le dipendenze era dichiarato il pacchetto `mongodb`, che però non veniva mai importato, perché Mongoose include gia il proprio driver. Una dipendenza inutile aumenta la superficie d'attacco, quindi è stata rimossa.

**Soluzione.**

```typescript
// PRIMA
app.use(cors({ origin: process.env.FRONTEND_URL || '*' }));
app.use(express.json());

// DOPO
app.use(helmet());
app.use(cors({ origin: process.env.FRONTEND_URL, credentials: true }));
app.use(hpp());
app.use(express.json({ limit: '10kb' }));
```

`helmet()` imposta diversi header di sicurezza in un colpo solo. Content Security Policy limita le risorse che una pagina può caricare. Strict Transport Security (HSTS) obbliga il browser a usare sempre HTTPS per quel dominio. `X-Frame-Options: SAMEORIGIN` impedisce ad altri siti di incorporare le nostre pagine in un iframe, prevenendo il clickjacking. `X-Content-Type-Options: nosniff` impedisce al browser di "indovinare" il tipo di un file e di eseguire come script qualcosa che non lo è. Referrer Policy limita le informazioni inviate ad altri siti quando si segue un link. Cross Origin Opener Policy e Cross Origi ResourcePolicy isolano la pagina dalle finestre e dalle richieste di altri domini. Infine helmet rimuove `X-Powered-By`.

Per CORS ho rimosso il fallback `'*'`. 
L'unica origine consentita è quella indicata in `FRONTEND_URL`, che viene validata all'avvio del server. Se manca o non è valida, il server non parte invece di ricadere sul carattere jolly.

`express.json({ limit: '10kb' })` fa sì che i corpi più grandi di 10 kilobyte vengano rifiutati con un errore 413 (Payload Too Large) prima ancora di essere analizzati, mitigando il rischio di denial of service.

`hpp()` protegge dall'HTTP Parameter Pollution. Se una richiesta contiene lo stesso parametro di query due volte (`?a=1&a=2`), Express lo trasforma in un array `['1', '2']`, e questo può aggirare i controlli che si aspettano un singolo valore. `hpp` tiene solo l'ultimo valore. Al momento l'API non legge parametri di query, quindi l'intervento è preventivo.

**Verifica.** I test automatici controllano che `Content-Security-Policy`, `Strict-Transport-Security`, `X-Frame-Options` e `X-Content-Type-Options: nosniff` siano presenti, che `X-Powered-By` sia assente e che un corpo più grande di 10 kb riceva 413.

### Gestione degli errori (A05) (A)

**Problema.** Nella baseline non esisteva un gestore centrale degli errori. Ogni handler terminava con un `catch { 500 }` che non scriveva niente nei log, quindi gli errori erano invisibili per chi gestisce il server. Gli errori che sfuggivano a questi blocchi, come quelli generati dal parser JSON, finivano nel gestore predefinito di Express.

**Soluzione.**

```typescript
// server/src/index.ts, DOPO
app.use((err: any, _req: Request, res: Response, _next: NextFunction) => {
  console.error(err); // il dettaglio finisce solo nei log del server
  if (err.name === 'CastError') { res.status(400).json({ error: 'ID non valido' }); return; }
  if (err.type === 'entity.too.large') { res.status(413).json({ error: 'Payload troppo grande' }); return; }
  if (err.type === 'entity.parse.failed') { res.status(400).json({ error: 'JSON non valido' }); return; }
  if (err.code === 11000) { res.status(409).json({ error: 'Risorsa già esistente' }); return; }
  res.status(500).json({ error: 'Errore del server' }); // nessuno stack trace al client
});
```

Questo gestore traduce gli errori noti nel codice HTTP corretto e, per tutti gli altri, restituisce un messaggio generico. Al client arriva quindi sempre e solo un messaggio che non rivela niente dell'implementazione, mentre il dettaglio completo dell'eccezione resta nei log del server per il debug.

**Verifica e correzioni successive.** Il primo test sul limite del body restituiva 500 invece di 413, perché il gestore non riconosceva l'errore prodotto da body-parser (il modulo che Express usa per leggere il JSON). 
E' stato corretto aggiungendo il controllo `err.type === 'entity.too.large'`. Allo stesso modo, un corpo con JSON malformato (per esempio `{"note": `) finiva nel ramo generico e restituiva 500. Ora è riconosciuto tramite `entity.parse.failed` e restituisce 400. Entrambi i casi sono coperti dai test automatici.

### Race condition (A04, A01) (A)

Una race condition di tipo "check-then-write" si verifica quando il codice prima controlla una condizione e poi, con un'operazione separata, scrive nel database. Se due richieste arrivano quasi nello stesso momento, entrambe possono superare il controllo prima che una delle due abbia scritto, e il risultato finale viola la regola che il controllo doveva garantire.

#### Registrazione e offerta di una macchina

**Problema.** Nella registrazione il codice cercava prima se lo username esisteva (`findOne`) e poi creava l'utente (`create`). Due richieste concorrenti con lo stesso username potevano superare entrambe il controllo. La seconda falliva sull'indice unico del database con un errore restituito come 500. 
Lo stesso schema era presente nell'offerta di una macchina, dove ogni utente può essere conducente di una sola macchina.

**Soluzione.** E' stato riomsso il controllo preventivo e lasciato che fosse il database a garantire l'unicità tramite l'indice `unique`, intercettando il suo errore (codice 11000) per restituire 409 Conflict.

```typescript
// PRIMA
const existing = await User.findOne({ username });
if (existing) { res.status(409)...; return; }
const user = await User.create({ username, password });

// DOPO
let user;
try {
  user = await User.create({ username, password });
} catch (e: any) {
  if (e.code === 11000) { res.status(409).json({ error: 'Username già in uso' }); return; }
  throw e;
}
```

Per le macchine, `Car.driverUsername` è unico. Anche lì il `findOne` preventivo è stato rimosso e l'errore 11000 viene trasformato in 409. Un indice unico di MongoDB è atomico, cioè il controllo e la scrittura avvengono come un unica operazione indivisibile. Anche con richieste concorrenti un solo inserimento può riuscire, perché non esiste più una finestra di tempo tra controllo e scrittura.

#### Salire in macchina (`POST /api/event/cars/:id/join`)

**Problema.** La rotta seguiva la sequenza: leggi la macchina, controllo che ci siano posti liberi, aggiungo il passeggero, salvo. Se due utenti chiedevano l'ultimo posto libero nello stesso momento, entrambi vedevano un posto disponibile ed entrambi venivano aggiunti, riempiendo la macchina oltre il numero di posti. Poi, l'utente veniva tolto dalle altre macchine (e la sua macchina eliminata) prima di essere aggiunto alla nuova. Se l'aggiunta falliva, perdeva il posto che aveva già.

```typescript
// PRIMA, check-then-write
if (car.passengers.length >= car.seats) { 400 'Macchina piena' }
await Car.updateMany({ passengers: req.username }, { $pull: { passengers: req.username } });
await Car.deleteMany({ driverUsername: req.username });
car.passengers.push(req.username!);
await car.save();
```

**Soluzione.** E' stato riscritto il join come un'unica operazione atomica, spostando il controllo dei posti dentro il filtro della scrittura:

```typescript
// DOPO, un'unica operazione atomica
const joined = await Car.findOneAndUpdate(
  {
    _id: car._id,
    driverUsername: mongoose.trusted({ $ne: req.username }),
    passengers: mongoose.trusted({ $ne: req.username }),
    $expr: mongoose.trusted({ $lt: [{ $size: '$passengers' }, '$seats'] }),
  },
  { $push: { passengers: req.username } },
  { new: true }
);
if (!joined) {
  res.status(409).json({ error: 'Macchina piena o modificata nel frattempo, riprova' });
  return;
}
await Car.updateMany(
  { _id: mongoose.trusted({ $ne: joined._id }), passengers: req.username },
  { $pull: { passengers: req.username } }
);
await Car.deleteMany({ driverUsername: req.username });
```

Il filtro praticamente dice:
"trova questa macchina, ma solo se l'utente non ne è il conducente, non è già tra i passeggeri e il numero di passeggeri è minore del numero di posti". MongoDB valuta il filtro e applica il `$push` sullo stesso documento come un'unica operazione. Se due richieste arrivano insieme per l'ultimo posto, solo la prima trova ancora la condizione `$size(passengers) < seats` vera. La seconda non trova nessun documento e riceve 409.

I controlli che precedono questa operazione (`car.passengers.length >= car.seats` e simili) sono rimasti, ma servono solo a dare messaggi d'errore chiari all'utente nel caso normale. 

Gli operatori `$expr` e `$ne` sono marcati con `mongoose.trusted()` perché altrimenti `sanitizeFilter` li bloccherebbe. Non introduce rischi perché l'unico dato dell'utente che contengono è `req.username`, che viene dal token firmato e verificato e non dal corpo della richiesta.

**Verifica.** Il test di concorrenza in `TESTS.ps1` crea una macchina con un solo posto e fa salire due utenti nello stesso istante. Il risultato atteso, e ottenuto, è esattamente un successo.

### Gestione dei segreti e della configurazione (A02, A05)

#### Segreti nella cronologia Git

**Problema.** Nei primi commit il file `server/.env` era versionato. 

**Soluzione.** E' stato aggiunto `.gitignore` e `.env.example`. Le credenziali però restano nella cronologia Git, quindi sono state considerate compromesse, e la password di Atlas è stata cambiata.


#### Validazione del segreto JWT (A)

**Problema.** Il codice usava `process.env.JWT_SECRET!` senza nessun controllo. Il punto esclamativo in TypeScript dice soltanto al compilatore "fidati, il valore c'è", ma non verifica niente a runtime. Il README e il `.env` originale contenevano il segnaposto `cambia-questa-chiave-segreta-in-produzione`, e niente impediva di avviare il server in produzione con quel valore. Chi conosce il segreto può firmare token validi per qualsiasi utente, anche con ruolo admin.

**Soluzione.** All'avvio il server controlla il segreto e si rifiuta di partire se è troppo corto:

```typescript
const secret = process.env.JWT_SECRET ?? '';
if (secret.length < 32) {
  console.error('JWT_SECRET troppo corto o mancante (minimo 32 caratteri). ...');
  process.exit(1); // fail-safe: il server non parte
}
if (/^(cambia|change|secret|example|placeholder)/i.test(secret)) {
  console.warn('JWT_SECRET sembra un placeholder. Sostituiscilo con un segreto casuale.');
}
```

#### Validazione delle altre variabili d'ambiente (A)

**Problema.** Se `FRONTEND_URL` mancava, la libreria `cors` riceveva `origin: undefined` e tornava silenziosamente a rispondere con `Access-Control-Allow-Origin: *`. Quindi, anche dopo aver tolto il fallback esplicito `'*'`, una variabile mancante avrebbe riprodotto lo stesso problema.

**Soluzione.** Seguendo la regola SEI CERT sull'ambiente di esecuzione, che dice di non fidarsi delle variabili d'ambiente, all'avvio vangono validate con Zod:

```typescript
// server/src/index.ts
const EnvSchema = z.object({
  MONGODB_URI: z.string().regex(/^mongodb(\+srv)?:\/\/\S+$/),
  FRONTEND_URL: z.url({ protocol: /^https?$/ }),
});
const env = EnvSchema.safeParse(process.env);
if (!env.success) {
  console.error("Variabili d'ambiente mancanti o non valide: " + env.error.issues.map((i) => i.path.join(".")).join(", "));
  process.exit(1);
}
```

Ora se `FRONTEND_URL` manca, il server non parte. Anche il valore `*` viene rifiutato, perché non è un URL. Nel messaggio d'errore compaiono solo i **nomi** delle variabili e mai i loro valori, per evitare di scrivere segreti nei log.

### Autenticazione (A07) (A)

#### Problemi

**Brute force illimitato.** Su `/login` e `/signup` non c'era nessun rate limiting e nessun blocco dell'account. Un attaccante poteva provare un numero illimitato di password.

**Enumerazione degli utenti tramite i tempi di risposta.** Se l'utente non esisteva, la risposta tornava subito, senza eseguire bcrypt. Se esisteva, il confronto con bcrypt rendeva la risposta visibilmente più lenta. Misurando il tempo di risposta, un attaccante poteva quindi capire quali username erano registrati, anche se il messaggio d'errore era lo stesso.

```typescript
// baseline
const user = await User.findOne({ username });
if (!user) {
  res.status(401).json({ error: 'Credenziali non valide' }); // risposta immediata
  return;
}
const isMatch = await user.comparePassword(password); // circa 280 ms
```

**Password policy debole.** La policy chiedeva almeno 6 caratteri, sia nella rotta sia nel modello Mongoose, e non aveva un massimo. bcrypt considera solo i primi 72 byte della password, quindi due password lunghe che differiscono solo dopo il settantaduesimo byte venivano considerate uguali.

#### Soluzione: memorizzazione delle credenziali

Le password sono salvate come hash bcrypt, che include un salt casuaale e il cost factor. L'hash viene calcolato nell'hook `pre('save')` del modello `User`, solo quando la password cambia. Questa parte era già corretta nella baseline.

La nuova policy richiede almeno 8 e al massimo 72 caratteri. Il massimo evita il troncamento di bcrypt. Non ho introdotto una scadenza forzata né l'obbligo di caratteri speciali, per lo più per i nuovi principi. Costringendo l'utente a mettere secrets con caratteri specifici, c'è il rischio che utilizzino password prevedibili.

#### Soluzione: flusso di login dopo l'hardening

```typescript
const MAX_FAILED = 5;
const LOCKOUT_MS = 15 * 60 * 1000;

const parsed = AuthSchema.safeParse(req.body); // 1. validazione con allow-list
if (!parsed.success) { 400 'Credenziali non valide' }

const user = await User.findOne({ username }); // 2. query sanificata

const DUMMY_HASH = '$2a$12$aaaa…'; // 3. tempo di risposta uniforme
const candidate = user ? user.password : DUMMY_HASH;
const isMatch = await bcrypt.compare(password, candidate);

if (!user || !isMatch) {
  if (user) {
    if (user.lockedUntil && user.lockedUntil > new Date()) { 429 } // 4. account già bloccato
    user.failedLogins += 1;
    if (user.failedLogins >= MAX_FAILED) {// 5. blocco dopo 5 errori
      user.lockedUntil = new Date(Date.now() + LOCKOUT_MS);
      user.failedLogins = 0;
    }
    await user.save();
  }
  401 'Credenziali non valide'// 6. messaggio generico
}
if (user.lockedUntil && user.lockedUntil > new Date()) { 429 } // 7. bloccato anche con password giusta
user.failedLogins = 0; user.lockedUntil = null; // 8. azzeramento dopo un login riuscito
```

**Verifica dell'hash fittizio.** `DUMMY_HASH` è un hash bcrypt sintatticamente valido (60 caratteri, cost 12): `bcrypt.compare` impiega circa 288 ms su di esso contro circa 276 ms su un hash reale, quindi i tempi sono praticamente indistinguibili. Se l'hash fosse malformato, `compare` terminerebbe subito con un errore e la protezione sui tempi non funzionerebbe affatto.

**Compromessi che sono stati scelti.** La registrazione restituisce 409 "Username già in uso", che è una forma lieve di enumerazione degli utenti. Gli username sono comunque pubblici nella lista dei partecipanti e perché il rate limit su `/api/auth` ne limita l'abuso automatizzato. Il blocco per account non si applica a `/signup`, perché lì non esiste ancora un account da proteggere. In quel caso intervengono il rate limit per IP e l'indice unico.

### Gestione della sessione con JWT (A07) (A)

**Problema.**

```typescript
// server/src/routes/auth.ts, baseline
jwt.sign({ id, username, role }, process.env.JWT_SECRET!, { expiresIn: '7d' });

// server/src/middleware/auth.ts, baseline
const decoded = jwt.verify(token, process.env.JWT_SECRET!) as { ... }; // algoritmo non fissato
req.role = decoded.role; // ruolo letto dal token
```

L'algoritmo accettato in fase di verifica non era fissato esplicitamente. La sessione durava 7 giorni senza nessun meccanismo di revoca. Il logout cancellava il token soltanto nel browser, ma un token copiato restava valido fino alla scadenza. Il ruolo veniva letto dal token e non dal database, quindi un utente eliminato o declassato manteneva i suoi privilegi fino alla scadenza del token. Infine, il token era restituito nel corpo JSON e salvato in `localStorage`, dove è leggibile da qualsiasi JavaScript in esecuzione nella pagina, compreso un eventuale script iniettato con un XSS.

**Soluzione e stato attuale.**

| Aspetto | Baseline | Stato attuale sul branch `Developement` |
|---|---|---|
| Firma | HS256 con segreto da variabile d'ambiente | invariato |
| Algoritmo in verifica | non fissato | `algorithms: ['HS256']` fissato in `jwt.verify` (A) |
| Segreto | non validato | lunghezza minima di 32 caratteri verificata all'avvio, altrimenti `process.exit(1)`; avviso se sembra un segnaposto (A, sezione "Gestione dei segreti e della configurazione") |
| Contenuto del token | `id`, `username`, `role` | invariato; il token non contiene dati sensibili |
| Scadenza | 7 giorni | ancora 7 giorni, da ridurre |
| Revoca e logout lato server | assente | ancora assente, da implementare |
| Conservazione nel client | `localStorage`, header `Authorization: Bearer` | invariato. |

### Controllo degli accessi (A01)

#### Autorizzazione verticale (RBAC)

Il controllo verticale verifica che un utente normale non possa usare le funzioni riservate agli amministratori. Questa parte era già presente nella baseline dove il campo `role` del modello accetta solo i valori `user` e `admin` (`enum`), con `user` come predefinito, e non viene mai preso dall'input dell'utente. La promozione ad admin avviene solo lato server, tramite `ADMIN_USERNAMES`.

Tutte le rotte admin sono protette a livello di router, quindi anche una rotta aggiunta in futuro risulta protetta automaticamente (deny by default):

```typescript
// server/src/routes/admin.ts
router.use(auth, adminOnly);

// server/src/middleware/auth.ts
export function adminOnly(req: AuthRequest, res: Response, next: NextFunction) {
  if (req.role !== 'admin') {
    res.status(403).json({ error: 'Accesso riservato agli amministratori' });
    return;
  }
  next();
}
```

Nel client la rotta `/admin` ha `meta: { adminOnly: true }` e una guardia nel router. È però solo una comodita di navigazione, che evita di mostrare una pagina inutile.
La protezione reale è quella lato server, verificata dai test (un utente normale riceve 403 su `/api/admin/*`). Inoltre un admin non può eliminare il proprio account.

#### Autorizzazione orizzontale (IDOR)

Il controllo orizzontale verifica che un utente non possa agire sulle risorse di un altro utente con lo stesso ruolo. Un IDOR (Insecure Direct Object Reference) si ha quando basta cambiare l'id nell'URL per modificare la risorsa di qualcun altro. Anche questo controllo era già presente nella baseline. Solo il conducente può modificare o eliminare la propria macchina, e il controllo è fatto lato server a ogni richiesta. E' stata aggiunta la validazione dell'id (A):

```typescript
// server/src/routes/event.ts, DELETE e PUT /cars/:id
if (!IdSchema.safeParse(req.params.id).success) { 400 }
const car = await Car.findById(req.params.id);
if (!car) { 404 }
if (car.driverUsername !== req.username) {
  res.status(403).json({ error: 'Non autorizzato' });
  return;
}
```

Le operazioni sulla propria partecipazione e sulla propria nota usano esclusivamente `req.userId`, che proviene dal token verificato, e mai un id passato dal client. Per questo un utente non può modificare i dati di un altro utente. Allo stesso modo, uscire da una macchina rimuove soltanto l'utente stesso (`req.username`).

I test automatici fanno provare a un secondo utente a eliminare e modificare la macchina del primo. Wntrambe le richieste ricevono 403, e la macchina esiste ancora dopo i tentativi.

### Robustezza del client (A)

**Problema.** `client/src/api.ts` chiamava sempre `res.json()` sulla risposta del server. Se la risposta non era JSON, per esempio una pagina di errore HTML restituita da un proxy, il client si bloccava con un `SyntaxError` incomprensibile per l'utente. Nel client c'erano anche un uso diffuso del tipo `any`, che disattiva i controlli di TypeScript, e blocchi `catch {}` vuoti in `AttendancePage.vue`, che nascondono gli errori.

**Soluzione.**

```typescript
// client/src/api.ts
// PRIMA
const data = await res.json();

// DOPO
const ct = res.headers.get('content-type') || '';
const data = ct.includes('application/json') ? await res.json() : { error: 'Errore del server' };
```

Ora il client controlla il tipo della risposta prima di analizzarla e, se non è JSON, mostra un messaggio leggibile invece di bloccarsi.

---

## Cose fatte bene dalla baseline

Alcune scelte della baseline erano già corrette e sono state mantenute. 

- Le password erano salvate con bcrypt con cost 12, calcolato in un hook `pre('save')`. - Il messaggio di login era generico ("Credenziali non valide") sia per utente inesistente sia per password errata. 
- Tutte le query che restituiscono utenti usavano `select('-password')`, così l'hash non esce mai dal server. 
- Il campo `role` era limitato da un `enum` con `user` come valore predefinito. 
- Il middleware `adminOnly` era applicato lato server a livello di router, e non solo nascondendo i pulsanti nell'interfaccia.
- C'era il controllo di proprietà sulle macchine contro l'IDOR. 
- C'era il controllo lato server che obbliga a partecipare all'evento prima di offrire o prendere un passaggio. 
- Un admin non poteva eliminare il proprio account. 
- L'interpolazione di Vue garantiva l'escaping automatico e non c'era nessun `v-html`.

---

## Test di sicurezza

### Test di integrazione automatici (A)

`TESTS.ps1` è uno script PowerShell che invia richieste reali all'API su `localhost:3001` e stampa PASS o FAIL per ogni controllo. La prima versione è stata generata con l'IA, poi è stato esteso a mano con i test che l'IA non aveva previsto (XSS, IDOR, join concorrente, JSON malformato e header di sicurezza.)

Ogni esecuzione usa username con un suffisso casuale (per esempio `tu1_12345`), così lo script si può rieseguire sullo stesso database senza conflitti con gli utenti creati nelle esecuzioni precedenti.

| Area | Caso | Atteso |
|---|---|---|
| Signup | dati validi | 201 e token |
| Signup | username duplicato | 409 |
| Signup | username di meno di 3 caratteri | 400 |
| Signup | password di meno di 8 caratteri | 400 |
| Signup | NoSQL injection `username: {"$gt": ""}` | 400 |
| Signup | password di più di 72 caratteri | 400 |
| Signup | username con spazi (fuori dalla allow-list) | 400 |
| Login | credenziali valide | 200 e token |
| Login | password errata | 401 |
| Login | utente inesistente | 401, con lo stesso messaggio della password errata |
| Login | NoSQL injection `username: {"$gt": ""}` | 400 |
| Body | payload di più di 10 kb | 413 |
| Body | JSON malformato `{"note": ` | 400 (prima era 500) |
| Header | `Content-Security-Policy`, `Strict-Transport-Security`, `X-Frame-Options` | presenti |
| Header | `X-Content-Type-Options: nosniff` | presente |
| Header | `X-Powered-By` | assente |
| JWT | nessun token, token malformato, token valido | 401, 401, 200 |
| Attendance | `yes`, `maybe`, `{"$gt": ""}` | 200, 400, 400 |
| Nota | nota valida, nota di 201 caratteri | 200, 400 |
| XSS | nota `<img src=x onerror=alert(1)>` | 200, restituita come stringa JSON identica |
| XSS | la lista partecipanti contiene l'utente con la nota | presente (verifica anche la correzione con `mongoose.trusted()` della sezione "NoSQL injection") |
| Macchine | `seats = 4` | 201 |
| Macchine | seconda macchina dello stesso conducente | 409 |
| Macchine | `seats` uguale a 0, 21, -1, 100 o `"4"` (stringa) | 400 |
| Id | `notanid` su DELETE, join, leave e PUT della macchina | 400 |
| IDOR | un utente diverso dal conducente prova `DELETE /api/event/cars/:id` | 403 |
| IDOR | un utente diverso dal conducente prova `PUT /api/event/cars/:id` | 403 |
| IDOR | la macchina esiste ancora dopo i tentativi | presente |
| Join | salire in macchina, ripetere il join, conducente sulla propria macchina | 200, 400, 400 |
| Join concorrente | due utenti salgono nello stesso istante su una macchina da 1 posto | 1 successo, passeggeri non superiori ai posti |
| Admin | un utente normale prova `GET /api/admin/users` e `DELETE /api/admin/users/:id` | 403 |
| Admin | id non valido con token admin | 400 (test commentato, perché richiede di inserire a mano `$ADMIN_TOKEN`) |

Il test di concorrenza lancia le due richieste in parallelo usando due runspace di PowerShell (`BeginInvoke`), cioè due esecuzioni indipendenti avviate insieme, in modo che arrivino al server praticamnete nello stesso momento.

**Per eseguirlo.** `cd server && npm run dev` e `./TESTS.ps1` dalla cartella del progetto.

## Appendice: uso dell'IA

### Uso dell'IA nel progetto

| Fase | Uso dell'IA |
|---|---|
| Baseline | generazione delle funzionalità mancanti: ruoli, pannello admin, nota utente |
| Hardening | suggerimenti di correzione, che sono stati verificati e adattati a mano |
| Test | generazione della prima versione dello script `TESTS.ps1` |

### Prompt per i test e analisi dell'output (A)

Il prompt è riportato anche all'inizio di `TESTS.ps1`:

```
Generate a PowerShell integration test script for a Node.js/Express REST API.
The script must cover: input validation (zod schemas), authentication (JWT bearer
token), NoSQL injection attempts, payload size limits, duplicate resource creation,
and role-based access control. For each test case print PASS/FAIL with the actual
vs expected HTTP status code. Use a shared helper function to avoid repetition.
The API runs on localhost:3001.
```

**Analisi dell'output.** Lo script generato copriva la validazione, ma non l'IDOR (cioè il 403 per un utente diverso dal conducente) né l'XSS. Il prompt chiedeva "role-based access control" e l'IA ha interpretato la richiesta testando solo il controllo verticale. Non testava né il blocco dell'account né il rate limit, nonostante si trattasse di un'API di autenticazione. Creava un utente fisso (`testuser1`) senza mai elimiarlo, quindi non era rieseguibile così com'era. I test admin erano lasciati commentati e richiedevano un token inserito a mano.

Il primo risultato ha però avuto un merito, un quanto ha fatto emergere un bug reale, perché il payload oltre i 10 kb restituiva 500 invece di 413 (sezione "Gestione degli errori").

Lo script è poi stato esteso a mano introducendo username con suffisso casuale per poterlo rieseguire e ho aggiunto i test XSS, i test IDOR con un secondo utente, il join concorrente, gli header di sicurezza, il JSON malformato e il caso `seats = 100`.

**Cosa l'IA ha fatto bene.** 
Il middleware `adminOnly` era applicato lato server a livello di router, `role` era limitato da un `enum`, le password erano protette con bcrypt con cost 12, il messaggio di login era generico, le query usavano `select('-password')`, c'erano i controlli di proprietà sulle macchine e non c'era nessun `v-html`.

### Consigli incompleti dell'IA durante il refactoring (A)

La revisione del codice fatta con l'IA consigliava di attivare `mongoose.set('sanitizeFilter', true)`, ma non avvertiva che questa opzione neutralizza anche gli operatori scritti nel codice. 
Dopo averla attivata, la query `{ $ne: null }` di `/attendees` ha smesso di funzionare e l'operatore `$expr` veniva rifiutato. Il problema è emerso solo durante i test e l'ho risolto con `mongoose.trusted()` (sezione "NoSQL injection"). Il consiglio in sé non era sbagliato, perché la misura di sicurezza era quella giusta, ma non sono stati segnalati gli effetti collaterali, e applicarlo alla cieca avrebbe rotto una funzionalità dell'applicazione.