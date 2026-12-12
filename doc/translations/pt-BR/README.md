<h1 align="center">
  <img src="../../resource/logo-tostore.svg" width="400" alt="ToStore">
</h1>

<p align="center">
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/pub/v/tostore.svg" alt="pub package"></a>
  <a href="https://pub.dev/packages/tostore/score"><img src="https://img.shields.io/pub/points/tostore.svg" alt="Pub Points"></a>
  <a href="https://pub.dev/packages/tostore/likes"><img src="https://img.shields.io/pub/likes/tostore.svg" alt="Pub Likes"></a>
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/pub/dm/tostore.svg" alt="Monthly Downloads"></a>
</p>

<p align="center">
  <a href="https://opensource.org/licenses/Apache-2.0"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License"></a>
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/badge/Platform-Multi--Platform-02569B?logo=dart" alt="Platform"></a>
  <img src="https://img.shields.io/badge/Architecture-Neural--Distributed-orange" alt="Architecture">
</p>

<p align="center">
  <a href="../../../README.md">English</a> |
  <a href="../zh-CN/README.md">简体中文</a> |
  <a href="../ja/README.md">日本語</a> |
  <a href="../ko/README.md">한국어</a> |
  <a href="../es/README.md">Español</a> |
  Português (Brasil) |
  <a href="../ru/README.md">Русский</a> |
  <a href="../de/README.md">Deutsch</a> |
  <a href="../fr/README.md">Français</a> |
  <a href="../it/README.md">Italiano</a> |
  <a href="../tr/README.md">Türkçe</a>
</p>

## Navegação Rápida
- [Por que armazenar](#why-tostore) | [Principais recursos](#key-features) | [Guia de instalação](#installation) | [Modo KV](#quick-start-kv) | [Modo Tabela](#quick-start-table) | [Modo de memória](#quick-start-memory)
- [Definição de Esquema](#schema-definition) | [Arquitetura Distribuída](#distributed-architecture) | [Chaves estrangeiras em cascata](#foreign-keys) | [Celular/Desktop](#mobile-integration) | [Servidor/Agente](#server-integration) | [Algoritmos de chave primária](#primary-key-examples)
- [Consultas Avançadas (JOIN)](#query-advanced) | [Agregação e estatísticas](#aggregation-stats) | [Lógica Complexa (Condição de Consulta)](#query-condition) | [Consulta reativa (assistir)](#reactive-query) | [Consulta de streaming](#streaming-query)
- [KV Avançado](#kv-advanced) | [Operações em lote](#bulk-operations) | [Garantia de recuperação](#recovery-durability) | [Recuperação híbrida (denso / esparso / texto completo)](#hybrid-advanced) | [TTL em nível de tabela](#ttl-config) | [Evicção por capacidade](#capacity-eviction) | [Paginação Eficiente](#query-pagination) | [Sonda de memória e recuperação síncrona (peek)](#query-peek) | [Cache de consulta](#query-cache) | [Expressões Atômicas](#atomic-expressions) | [Transações](#transactions)
- [Administração](#database-maintenance) | [Configuração de segurança](#security-config) | [Otimização de tamanho](#bundle-size) | [Tratamento de erros](#error-handling) | [Desempenho e diagnóstico](#performance) | [Contribuir](#contribute) | [Assistentes de IA](#for-ai-coding-assistants)

## <a id="why-tostore"></a>Por que escolher a ToStore?

O ToStore é um mecanismo de dados de nova geração para a era da AGI, cobrindo cenários locais, de borda e na nuvem com uma arquitetura unificada. Unifica dados estruturados relacionais, chave-valor, vetores densos, vetores neurais esparsos e texto não estruturado; com busca de texto completo BM25, busca vetorial, recuperação neural esparsa e busca híbrida multimodal — fusão de associação semântica e recuperação factual precisa. O desempenho de operações e recuperação é logicamente desacoplado da escala de dados — mesmo um nó único comum na borda sustenta volumes ultra grandes, com capacidade limitada pelo espaço em disco.

A modelagem em tempo de execução e os caminhos sem bloqueio mantêm a evolução da arquitetura sempre online: alterações declarativas de esquema, rotação de chaves e refatoração massiva concluem sem downtime. Suporta modelagem autônoma e evolução dinâmica de memória de agentes, além de O&M automatizado, evolução autônoma e iteração contínua — sem interromper o serviço. Seus recursos de banco de dados de nível empresarial incluem transações ACID, consultas relacionais complexas (JOINs, chaves estrangeiras em cascata), TTL no nível da tabela, evicção por capacidade (FIFO / LRU), agregações, expressões atômicas, criptografia, isolamento multi-espaço com compartilhamento global, recuperação automática e um protocolo padronizado de códigos de status — atendendo cargas de alta concorrência, simulação em sandbox e multi-tenant, e encaixando-se naturalmente às necessidades dos agentes: metabolismo de memória, isolamento cognitivo do sujeito e compartilhamento de conhecimento coletivo, feedback determinístico e autocorreção.

À medida que mundos abertos imersivos, realidade mista e agentes companheiros sempre ativos entram em produção, a computação se estende ao dispositivo: terminais tornam-se nós inteligentes de geração local, percepção do ambiente, decisões em tempo real e colaboração de dados. Arquiteturas convencionais de propósito único lutam para satisfazer ao mesmo tempo baixa latência, alta disponibilidade, offline-first e evolução online. Nascido originalmente das demandas fundamentais de P&D do motor de geração de realidade [ToWorld](https://github.com/TowayWorld/toworld) e em evolução contínua como um motor de dados independente de propósito geral, o ToStore surge para isso — com arquitetura de nós Self-Routing e múltiplos algoritmos de chave primária distribuída, os nós são altamente autônomos e escalam horizontalmente de forma elástica. Use-o imediatamente como banco de dados embarcado local-first, ou evolua para um cluster multinó na nuvem com colaboração borda–nuvem — base de dados para aplicações LLM, interação multimodal, memória de agentes de curto e longo prazo, RAG, bases de conhecimento locais, modelagem espacial e colaboração autônoma de IA no dispositivo.

## <a id="key-features"></a>Principais recursos

- 🤖 **Evolução em tempo de execução e O&M inteligente**
  - Alterações de esquema declarativas — refatoração automática, sem versionamento manual
  - Rotação de chaves, migração de esquema, refatoração massiva — tudo online, transparente ao negócio
  - Especificação de estado integrada para O&M automatizado e reconhecimento de Agentes
  - Suporta evolução autônoma e iteração contínua sem interromper o serviço

- 🧠 **Arquitetura distribuída de auto-roteamento**
  - Arquitetura de nós de auto-roteamento que desacopla o endereçamento físico da escala de dados
  - Nós altamente autônomos colaboram para construir uma topologia de dados flexível
  - Escalabilidade horizontal elástica; expansão dinâmica e distribuição de tarefas conforme a carga

- 🌐 **Motor de dados unificado entre plataformas**
  - API unificada em mobile, desktop, servidor e Web (Wasm / IndexedDB)
  - Armazenamento multimodelo: tabelas relacionais, KV, vetores densos / esparsos e texto
  - SDK em Dart puro sem binários nativos — escala da borda local até a nuvem

- 🔍 **Consultas estruturadas e busca híbrida**
  - Predicados complexos, JOINs, agregações, TTL de tabela e evicção FIFO / LRU
  - Busca de texto completo BM25, busca vetorial e recuperação esparsa em uma cadeia
  - Ranking por fusão multi-caminho (ponderada / RRF) com pontuações e diagnósticos

- ⚡ **Execução paralela e agendamento de recursos**
  - Cold start constante ~35 ms, independente da escala de dados
  - Agendamento de carga com reconhecimento de recursos; decomposição paralela multi-nó
  - Divisão temporal que mantém as animações da interface suaves mesmo sob carga pesada

- 🔐 **Offline-First e privacidade**
  - Mantenha os dados no dispositivo e utilizáveis offline, reduzindo a dependência da nuvem e a superfície de exposição
  - Isolamento multi-espaço com compartilhamento global opcional — pronto para multiusuário / multitenant
  - Criptografia em repouso ChaCha20-Poly1305 e AES-256-GCM integrada
  - Verificado por meio de múltiplos cenários complexos de recuperação de desastres

## <a id="installation"></a>Instalação

> [!IMPORTANT]
> **Atualizando da v2.x?** Leia o [Guia de atualização da v3.x](../../UPGRADE_GUIDE_v3.md) para etapas críticas de migração e alterações significativas.

Adicione `tostore` ao seu `pubspec.yaml`:

```yaml
dependencies:
  tostore: ^3.6.5
```

### For AI Coding Assistants

Ao gerar código cliente do ToStore com um assistente de IA, forneça o corpus em arquivo único [`llms-full.txt`](../../../llms-full.txt) — por exemplo `@llms-full.txt` no IDE, envie/cole o arquivo, ou indexe a [raw URL](https://raw.githubusercontent.com/TowayWorld/tostore/main/llms-full.txt) na documentação do assistente. Ele traz assinaturas de API, restrições e antipadrões para alinhar o modelo à superfície pública real. Índice: [`llms.txt`](../../../llms.txt).

## <a id="quick-start"></a>Início rápido

> [!TIP]
> **Como você deve escolher um modo de armazenamento?**
> 1. [**Modo de valor-chave (KV)**](#quick-start-kv): Melhor para acesso de configuração, gerenciamento de estado disperso ou armazenamento de dados JSON. É a maneira mais rápida de começar.
> 2. [**Modo de tabela estruturada**](#quick-start-table): Melhor para dados comerciais essenciais que precisam de consultas complexas, validação de restrições ou governança de dados em grande escala. Ao inserir a lógica de integridade no mecanismo, você pode reduzir significativamente os custos de desenvolvimento e manutenção da camada de aplicação.
> 3. [**Modo de memória**](#quick-start-memory): Melhor para computação temporária, testes de unidade, caches em memória limitados (TTL e evicção por capacidade FIFO / LRU) ou **gerenciamento de estado global ultrarrápido**. Com consultas globais e ouvintes `watch`, você pode remodelar a interação do aplicativo sem manter uma pilha de variáveis ​​globais.

### <a id="quick-start-kv"></a>Armazenamento de valor-chave (KV)
Este modo é adequado quando você não precisa de tabelas estruturadas predefinidas. É simples, prático e apoiado por um mecanismo de armazenamento de alto desempenho. **Sua arquitetura de indexação eficiente mantém o desempenho da consulta altamente estável e extremamente responsivo, mesmo em dispositivos móveis comuns em escalas de dados muito grandes.** Os dados em diferentes espaços são naturalmente isolados, enquanto o compartilhamento global também é suportado.

```dart
// Initialize the database
final db = await ToStore.open();

// Set key-value pairs (supports String, int, bool, double, Map, List, Json, and more)
await db.setValue('user_profile', {
  'name': 'John',
  'age': 25,
});

// Switch space - isolate data for different users
await db.switchSpace(spaceName: 'user_123');

// Set a globally shared variable (isGlobal: true enables cross-space sharing, such as login state)
await db.setValue('current_user', 'John', isGlobal: true);

// Automatic expiration cleanup (TTL)
// Supports either a relative lifetime (ttl) or an absolute expiration time (expiresAt)
await db.setValue('temp_config', 'value', ttl: Duration(hours: 2));
await db.setValue('session_token', 'abc', expiresAt: DateTime(2026, 2, 28));

// Read data
final profile = await db.getValue('user_profile'); // Map<String, dynamic>

// Listen for real-time value changes (useful for refreshing local UI without extra state frameworks)
db.watchValue('current_user', isGlobal: true).listen((value) {
  print('Logged-in user changed to: $value');
});

// Listen to multiple keys at once
db.watchValues(['current_user', 'login_status']).listen((map) {
  print('Multiple config values were updated: $map');
});

// Remove data
await db.removeValue('current_user');
```

> [!TIP]
> **Precisa de mais recursos de valor-chave?**
> Para operações avançadas, como leitura segura de tipos (`getInt`, `getBool`), incremento atômico, pesquisa de prefixo, **consultas encadeadas paginadas de registros** (`db.kv.query()`), consulte [**Operações avançadas de valor-chave (db.kv)**](#kv-advanced).

#### Exemplo de atualização automática da interface do Flutter
No Flutter, `StreamBuilder` mais `watchValue` oferece um fluxo de atualização reativa muito conciso:

```dart
StreamBuilder(
  // When listening to a global variable, remember to set isGlobal: true
  stream: db.watchValue('current_user', isGlobal: true),
  builder: (context, snapshot) {
    // snapshot.data is the latest value of 'current_user' in KV storage
    final user = snapshot.data ?? 'Not logged in';
    return Text('Current user: $user');
  },
)
```

### <a id="quick-start-table"></a>Modo Tabela Estruturada
O CRUD em tabelas estruturadas exige que o esquema seja criado antecipadamente (consulte [Definição do esquema](#schema-definition)). Abordagens de integração recomendadas para diferentes cenários:
- **Móvel/Desktop**: Para [cenários de inicialização frequentes](#mobile-integration), é recomendado passar `schemas` durante a inicialização.
- **Servidor/Agente**: Para [cenários de longa duração](#server-integration), é recomendado criar tabelas dinamicamente por meio de `createTables`.

```dart
// 1. Initialize the database
final db = await ToStore.open();

// 2. Insert data (prepare some base records)
final result = await db.insert('users', {
  'username': 'John',
  'email': 'john@example.com',
  'age': 25,
});

// Unified operation result model: DbResult
// It is recommended to check hasErrors
if (!result.hasErrors) {
  print('Insert succeeded, generated primary key ID: ${result.firstPrimaryKey}');
} else {
  print('Insert failed: ${result.message}');
}

// Chained query (see [Query Operators](#query-operators); supports =, !=, >, <, LIKE, IN, and more)
final users = await db.query('users')
    .where('age', '>', 20)
    .where('username', 'like', '%John%')
    .orderByDesc('age')
    .limit(20);

// Update and delete
await db.update('users', {'age': 26}).where('username', '=', 'John');
await db.delete('users').where('username', '=', 'John');

// Real-time listening (see [Reactive Query](#reactive-query) for more details)
db.query('users').where('age', '>', 18).watch().listen((users) {
  print('Users matching the condition have changed: $users');
});

// Pair with Flutter StreamBuilder for automatic local UI refresh
StreamBuilder(
  stream: db.query('users').where('age', '>', 18).watch(),
  builder: (context, snapshot) {
    final users = snapshot.data ?? [];
    return ListView.builder(
      itemCount: users.length,
      itemBuilder: (context, index) => Text(users[index]['username']),
    );
  },
);
```

### <a id="quick-start-memory"></a>Modo de memória

Para cenários como armazenamento em cache, computação temporária ou cargas de trabalho que não precisam de persistência em disco, você pode inicializar um banco de dados puro na memória por meio de `ToStore.memory()`. Nesse modo, todos os dados, incluindo esquemas, índices e pares de valores-chave, residem inteiramente na memória para desempenho máximo de leitura/gravação.

O modo memória oferece várias estratégias de evicção: [TTL em nível de tabela](#ttl-config) / TTL de KV por tempo, e [Evicção por capacidade](#capacity-eviction) (**FIFO / LRU**) por contagem ou tamanho—separadas ou juntas, para dados quentes expirarem no prazo ou permanecerem limitados. Ideal para caches de sessão, pools de resultados e caminhos sensíveis à memória.

#### 💡 Também funciona como gerenciamento de estado global
Você não precisa de uma pilha de variáveis globais ou de uma estrutura pesada de gerenciamento de estado. Ao combinar o modo de memória com `watchValue` ou `watch()`, você pode obter atualização de interface do usuário totalmente automática em widgets e páginas. Ele mantém as poderosas habilidades de recuperação de um banco de dados e, ao mesmo tempo, oferece uma experiência reativa muito além das variáveis ​​comuns, tornando-o ideal para estado de login, configuração em tempo real ou contadores de mensagens globais.

> [!CAUTION]
> **Nota**: Os dados criados no modo de memória pura são completamente perdidos depois que o aplicativo é fechado ou reiniciado. Não o use para dados comerciais essenciais.

```dart
// Pure in-memory DB — TTL and/or FIFO/LRU capacity eviction as needed
final memDb = await ToStore.memory(
  config: DataStoreConfig(
    kvCapacityConfig: CapacityConfig(
      maxEntries: 5000,
      policy: CapacityEvictionPolicy.lru,
    ),
  ),
);

// Set a global state value (for example: unread message count)
await memDb.setValue('unread_count', 5, isGlobal: true);

// Listen from anywhere in the UI without passing parameters around
memDb.watchValue<int>('unread_count', isGlobal: true).listen((count) {
  print('UI automatically sensed the message count change: $count');
});

// All CRUD, KV access, and vector search run at in-memory speed
await memDb.insert('active_users', {'name': 'Marley', 'status': 'online'});
```


## <a id="schema-definition"></a>Definição de esquema
**Defina uma vez e deixe o mecanismo lidar com a governança automatizada de ponta a ponta para que seu aplicativo não precise mais de manutenção pesada de validação.**

Os seguintes exemplos móveis, do lado do servidor e de agente reutilizam `appSchemas` definidos aqui.


### Visão geral do esquema de tabela

```dart
const userSchema = TableSchema(
  name: 'users', // Table name, required
  tableId: 'users', // Unique identifier of the table, optional
  primaryKeyConfig: PrimaryKeyConfig(
    name: 'id', // Primary key field name, defaults to id
    type: PrimaryKeyType.sequential, // Primary key auto-generation strategy
    sequentialConfig: SequentialIdConfig(
      initialValue: 1000, // Initial value for sequential IDs
      increment: 1, // Step size
      useRandomIncrement: false, // Whether to use random step sizes
    ),
  ),
  fields: [
    FieldSchema(
      name: 'username', // Field name, required
      type: DataType.text, // Field data type, required
      nullable: false, // Whether null is allowed
      minLength: 3, // Minimum length
      maxLength: 32, // Maximum length
      unique: true, // Whether it must be unique
      fieldId: 'username', // Stable field identifier, optional, used to detect field renames
      comment: 'Login name', // Optional comment
    ),
    FieldSchema(
      name: 'status',
      type: DataType.integer,
      minValue: 0, // Minimum numeric value
      maxValue: 150, // Maximum numeric value
      defaultValue: 0, // Static default value
      createIndex: true, // Shortcut for creating an index
    ),
    FieldSchema(
      name: 'created_at',
      type: DataType.datetime,
      nullable: false,
      defaultValueType: DefaultValueType.currentTimestamp, // Automatically fill with current time
      createIndex: true,
    ),
  ],
  indexes: const [
    IndexSchema(
      indexName: 'idx_users_status_created_at', // Optional index name
      fields: ['status', 'created_at'], // Composite index fields
      unique: false, // Whether it is a unique index
      type: IndexType.btree, // Index type: btree/vector
    ),
  ],
  foreignKeys: const [], // Optional foreign-key constraints; see "Foreign Keys & Cascading"
  isGlobal: false, // Whether this is a global table; true means it can be shared across spaces
  ttlConfig: null, // Optional table-level TTL; see "Table-level TTL"
  capacityConfig: null, // Optional capacity eviction; see "Capacity Eviction"
);

const appSchemas = [userSchema];
```

- **Mapeamentos `DataType` comuns**:
  | Tipo | Tipo de dardo correspondente | Descrição |
  | :--- | :--- | :--- |
| `integer` | `int` | Inteiro padrão, adequado para IDs, contadores e dados semelhantes |
  | `bigInt` | `BigInt` / `String` | Inteiros grandes; recomendado quando os números excedem 18 dígitos para evitar perda de precisão |
  | `double` | `double` | Número de ponto flutuante, adequado para preços, coordenadas e dados semelhantes |
  | `text` | `String` | String de texto com restrições de comprimento opcionais |
  | `blob` | `Uint8List` | Dados binários brutos |
  | `boolean` | `bool` | Valor booleano |
  | `datetime` | `DateTime` / `String` | Data/hora; armazenado internamente como ISO8601 |
  | `array` | `List` | Tipo de lista ou array |
  | `json` | `Map<String, dynamic>` | Objeto JSON, adequado para dados estruturados dinâmicos |
  | `vector` | `VectorData` / `List<num>` | Vetores densos para recuperação semântica de vizinhos próximos (embeddings) |
  | `sparse` | `SparseVectorData` | Vetores neurais esparsos para recuperação esparsa |

- **`PrimaryKeyType` estratégias de geração automática**:
  | Estratégia | Descrição | Características |
  | :--- | :--- | :--- |
| `none` | Sem geração automática | Você deve fornecer manualmente a chave primária durante a inserção |
  | `sequential` | Incremento sequencial | Bom para IDs amigáveis, mas menos adequado para desempenho distribuído |
  | `timestampBased` | Baseado em carimbo de data/hora | Recomendado para ambientes distribuídos |
  | `datePrefixed` | Prefixado por data | Útil quando a legibilidade da data é importante para o negócio |
  | `shortCode` | Chave primária de código curto | Compacto e adequado para exibição externa |

> Todas as chaves primárias são armazenadas como `text` (`String`) por padrão.


### Restrições e validação automática

Você pode escrever regras de validação comuns diretamente em `FieldSchema`, evitando lógica duplicada no código da aplicação:

- `nullable: false`: restrição não nula
- `minLength` / `maxLength`: restrições de comprimento de texto
- `minValue` / `maxValue`: restrições de intervalo inteiro ou de ponto flutuante
- `defaultValue` / `defaultValueType`: valores padrão estáticos e valores padrão dinâmicos
- `unique`: restrição única
- `createIndex`: crie índices para filtragem, classificação ou relacionamentos de alta frequência
- `fieldId` / `tableId`: auxilia na detecção de renomeação de campos e tabelas durante a migração

Além disso, `unique: true` cria automaticamente um índice exclusivo de campo único. `createIndex: true` e chaves estrangeiras criam automaticamente índices normais de campo único. Use `indexes` quando precisar de índices compostos, índices nomeados ou índices de recuperação de texto completo / esparsos / vetoriais. Pontos fortes e cenários típicos: [Qual índice usar](#hybrid-advanced).

### <a id="schema-evolution"></a>Evolução do esquema (Schema Evolution)

O mecanismo detecta automaticamente mudanças estruturais (adição, remoção ou renomeação de tabelas/campos, ajustes de atributos, mudanças de índices etc.) e conclui a migração de dados—sem versionamento manual nem scripts. Os `schemas` declarativos evoluem em `ToStore.open()`; em tempo de execução também use `updateSchema`—**transparente para o negócio**, sem interromper leituras nem escritas.

#### <a id="promote-primary-key"></a>Promover um campo único a chave primária

É possível promover um campo existente **único e não nulo** a chave primária (renomeação opcional; com dados existentes; transparente para o negócio). **Não combine** com `setPrimaryKeyConfig`.

- **Mobile (`schemas` declarativos)**: Detectado automaticamente em `ToStore.open()`. A chave primária de destino **deve** ser `PrimaryKeyType.none` (valores vêm do campo único de origem; outros tipos auto-gerados não são suportados). Se o nome coincidir, basta o nome; para renomear, informe o `fieldId` de origem em `fromFieldId`.
- **Servidor (runtime)**: Chame `updateSchema(...).promoteFieldToPrimaryKey(sourceFieldName: ..., targetPrimaryKeyName: ...)`. `targetPrimaryKeyName` é opcional; omita para manter o nome do campo de origem.

### Escolhendo um método de integração

- **Celular/Desktop**: Melhor ao passar `appSchemas` diretamente para `ToStore.open(...)`
- **Servidor/Agente**: Melhor ao criar esquemas dinamicamente em tempo de execução via `createTables(appSchemas)`


## <a id="mobile-integration"></a>Integração para dispositivos móveis, desktop e outros cenários de inicialização frequentes

📱 **Exemplo**: [mobile_quickstart.dart](../../../example/lib/mobile_quickstart.dart)

```dart
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

// On Android/iOS, resolve the app's writable directory first, then pass dbPath explicitly
final docDir = await getApplicationDocumentsDirectory();
final dbRoot = p.join(docDir.path, 'common');

// Reuse the appSchemas defined above
final db = await ToStore.open(
  dbPath: dbRoot,
  schemas: appSchemas,
);

// Multi-space architecture - isolate data for different users
await db.switchSpace(spaceName: 'user_123');
```

### Acompanhar o Progresso de Inicialização

Alterações normais de esquema são transparentes para a lógica de negócio e não bloqueiam a inicialização. Apenas em casos excepcionais raros específicos de aplicativos móveis frequentemente fechados à força (por exemplo, uma breve validação de dados e recuperação de falhas após uma saída anormal) a inicialização pode levar um tempo perceptível — use `onStartupProgress` para exibir uma tela de abertura ou um indicador de progresso:

```dart
final db = await ToStore.open(
  dbPath: dbRoot,
  schemas: appSchemas,
  onStartupProgress: (progress, stage) {
    // progress: 0.0 – 1.0  |  stage: opening → recovering → optimizing → ready
    print('Progresso de inicialização ${(progress * 100).toStringAsFixed(0)}% [$stage]');
    // Atualizar tela de abertura / barra de progresso
  },
);
// Banco de dados totalmente pronto
```

Etapas:
- `opening` — Carregando configuração, preparando o motor base
- `recovering` — Verificações de segurança e recuperação após falha
- `optimizing` — Ajuste interno do motor e otimização estrutural
- `ready` — Inicialização concluída, pronto para uso


### Mantendo o estado de login e logout (espaço ativo)

Multiespaço é ideal para **isolar dados do usuário**: um espaço por usuário, ativado no login. Com o **Active Space** e opções de fechamento, você pode manter o usuário atual durante as reinicializações do aplicativo e oferecer suporte a um comportamento de logout limpo.

- **Manter estado de login**: depois de mudar um usuário para seu próprio espaço, marque esse espaço como ativo. A próxima inicialização pode entrar nesse espaço diretamente ao abrir a instância padrão, sem uma etapa "padrão primeiro, depois alterne".
- **Logout**: Quando o usuário efetuar logout, feche o banco de dados com `keepActiveSpace: false`. O próximo lançamento não entrará automaticamente no espaço do usuário anterior.

```dart
// After login: switch to the user's space and mark it active
await db.switchSpace(spaceName: 'user_$userId', keepActive: true);

// Optional: strictly stay in default when needed (for example, login screen only)
// final db = await ToStore.open(..., applyActiveSpaceOnDefault: false);

// On logout: close and clear the active space so the next launch starts from default
await db.close(keepActiveSpace: false);
```


## <a id="server-integration"></a>Integração do lado do servidor/agente (cenários de longa duração)

🖥️ **Exemplo**: [server_quickstart.dart](../../../example/lib/server_quickstart.dart)

```dart
final db = await ToStore.open();

// Create table structures while the process is running
await db.createTables(appSchemas);

// Online schema updates
final result = await db.updateSchema('users')
  .renameTable('users_new')                // Rename table
  .modifyField(
    'username',
    minLength: 5,
    maxLength: 20,
    unique: true
  )                                        // Modify field attributes
  .renameField('old_name', 'new_name')     // Rename field
  .removeField('deprecated_field')         // Remove field
  .addField('created_at', type: DataType.datetime)  // Add field
  .removeIndex(fields: ['age'])            // Remove index
  .setPrimaryKeyConfig(                    // Change auto-generated PK strategy; avoid when the table already has data
    const PrimaryKeyConfig(type: PrimaryKeyType.shortCode)
  );
// Promote a unique field to PK (see promote-primary-key section; do not chain with the above):
// await db.updateSchema('users').promoteFieldToPrimaryKey(
//   sourceFieldName: 'user_id',
//   targetPrimaryKeyName: 'uid', // optional; omit to keep the source field name
// );

// Monitor migration progress
final taskId = result.taskId;
if (taskId != null) {
  // Inspect migration metadata
  print('Estimated duration: ${result.estimateDuration?.inMilliseconds} ms');
  print('Migration write mode: ${result.writeMode}'); // e.g. MigrationWriteMode.indexOnly

  final status = await db.queryMigrationTaskStatus(taskId);
  print('Migration progress: ${status?.progressPercentage}%');
}

// Optional performance tuning for pure server workloads
// yieldDurationMs controls how often long-running work yields time slices.
// The default is tuned to 8ms to keep frontend UI animations smooth.
// In environments without UI, 50ms is recommended for higher throughput.
final dbServer = await ToStore.open(
  config: DataStoreConfig(yieldDurationMs: 50),
);
```


## <a id="advanced-usage"></a>Uso Avançado

ToStore fornece um rico conjunto de recursos avançados para cenários de negócios complexos:


### <a id="kv-advanced"></a>Operações Avançadas de Valor-Chave (db.kv)

Para cenários de valor-chave mais complexos, recomenda-se usar o namespace `db.kv`. Ele fornece um conjunto completo de APIs com isolamento de espaço, compartilhamento global, diversos tipos de dados, e consultas/filtros complexos encadeados (ex.: `db.kv.query().prefix(...).orderBy...().limit(...)` para paginação, ordenação, filtro de expiração etc.).

- **Acesso Básico (Basic Access)**
  ```dart
  // Definir valor (suporta String, int, bool, double, Map, List, etc.)
  await db.kv.set('key', 'value', ttl: Duration(hours: 1));
  
  // Obter valor dinâmico bruto
  dynamic val = await db.kv.get('key');

  // Remover uma única chave
  await db.kv.remove('key');
  ```

- **Getters Seguros (Type-Safe Getters)**
  Recupere dados diretamente no formato de destino sem conversão manual:
  ```dart
  String? name = await db.kv.getString('user_name');
  int? age = await db.kv.getInt('user_age');
  bool? isVip = await db.kv.getBool('is_vip');
  Map<String, dynamic>? profile = await db.kv.getMap('profile');
  List<String>? tags = await db.kv.getList<String>('tags');
  ```

- **Operações em lote (Bulk Operations)**
  Processe eficientemente vários pares de valor-chave em uma única operação:
  ```dart
  // Definir em lote
  await db.kv.setMany({
    'theme': 'dark',
    'language': 'pt_BR',
  });

  // Remover em lote
  await db.kv.removeKeys(['temp_1', 'temp_2']);
  ```

- **Contadores Atômicos (Atomic Increment)**
  Aumente ou diminua valores numéricos com segurança em cenários de alta simultaneidade:
  ```dart
  // Incrementar em 1 (padrão)
  await db.kv.setIncrement('view_count');
  // Decrementar em 5 (passando um valor negativo)
  await db.kv.setIncrement('stock_count', amount: -5);
  ```

- **Consulta encadeada de registros (db.kv.query)**
  API encadeada semelhante a `db.query()`, para consultar **registros** chave-valor (incluindo o `value` decodificado), com suporte a paginação. Diferente de `getKeys` (apenas nomes de chave), isto retorna registros completos.


  ```dart
  // Página inicial: filtrar por prefixo, ordenar por data de atualização desc, 20 por página
  final page = await db.kv.query()
      .prefix('setting_')
      .orderByUpdatedAtDesc() // ou orderByKeyAsc / orderByKeyDesc / orderByUpdatedAtAsc
      .limit(20);

  for (final record in page.data) {
    // record contém: key, value, updated_at, expires_at
    print('${record['key']} = ${record['value']}');
  }

  // Recomendado: paginar com next() / prev() (igual às consultas de tabela, mais simples)
  if (page.hasMore) {
    final page2 = await page.next();
    print('Próxima página: ${page2.data.length}');
    if (page2.hasPrev) {
      final back = await page2.prev();
      print('Página anterior: ${back.data.length}');
    }
  }

  // Paginação por Offset (mutuamente exclusiva com cursor; para páginas profundas prefira next() acima)
  final byOffset = await db.kv.query()
      .orderByKeyAsc()
      .limit(20)
      .offset(20);

  // Total de registros que correspondem (sem prefix é agregação de metadados O(1))
  final total = await db.kv.query().prefix('setting_').count();

  // Obter o primeiro registro correspondente
  final first = await db.kv.query().prefix('setting_').orderByKeyAsc().first();

  // Espaço KV global
  final globalPage = await db.kv.query(isGlobal: true).limit(50);

  // Por padrão filtra registros expirados; para incluir expirados ainda não limpos:
  final withExpired = await db.kv.query()
      .includeExpired()
      .limit(20);
  ```

  Métodos encadeados comuns:

  | Método | Descrição |
  | --- | --- |
  | `prefix(String)` | Filtrar por prefixo da key |
  | `orderByKeyAsc` / `orderByKeyDesc` | Ordenar por key (chave primária) |
  | `orderByUpdatedAtAsc` / `orderByUpdatedAtDesc` | Ordenar por `updated_at` |
  | `limit(n)` | Máximo de itens nesta página (recomendado especificar sempre) |
  | `offset(n)` | Paginação por deslocamento (limpa o cursor) |
  | `cursor(token)` | Apenas cenários especiais: passar Token de paginação entre processos/rede |
  | `includeExpired([true])` | Incluir registros expirados ainda não limpos |
  | `count()` | Contar itens correspondentes |
  | `first()` | Retornar o primeiro registro (não afeta o limit do builder original) |

  Resultado da consulta `QueryResult`: na paginação diária use `hasMore` / `hasPrev` + `next()` / `prev()`; `nextCursorToken` / `prevCursorToken` apenas para transmissão entre pontas e cenários especiais (uso igual às consultas de tabela).

- **Exploração & Gerenciamento (Discovery & Management)**
  ```dart
  // Enumerar apenas nomes de chave (sem value); opcional prefix / limit / offset
  final keys = await db.kv.getKeys(prefix: 'setting_');
  final pageKeys = await db.kv.getKeys(
    prefix: 'setting_',
    limit: 100,
    offset: 0,
  );

  // Contar o total de chaves no espaço atual
  final count = await db.kv.count();

  // Verificar se uma chave existe e não expirou
  final exists = await db.kv.exists('config_cache');

  // Sonda de memória (síncrona, apenas em cache — ver [Sonda de memória e recuperação síncrona (peek)](#query-peek))
  final theme = db.kv.peekGet('theme') ?? await db.kv.get('theme');
  if (db.kv.peekExists('config_cache')) { /* ... */ }

  // Limpar todos os dados KV no espaço atual
  await db.kv.clear();
  ```

- **Gerenciamento de Ciclo de Vida (TTL)**
  Inspecione ou atualize as configurações de expiração para chaves existentes:
  ```dart
  // Obter a duração restante
  Duration? ttl = await db.kv.getTtl('token');

  // Atualizar o TTL para uma chave existente (expira em 7 dias)
  await db.kv.setTtl('token', Duration(days: 7));
  ```

- **Monitoramento Reativo (Reactive Watch)**
  ```dart
  // Monitorar uma única chave
  db.kv.watch<int>('unread_count').listen((count) => print(count));

  // Monitorar um snapshot de várias chaves
  db.kv.watchValues(['theme', 'font_size']).listen((map) => print(map));
  ```

- **Compartilhamento Global (isGlobal)**
  Todos os métodos acima suportam o parâmetro opcional `isGlobal`: `true` para o espaço global (compartilhado entre todos os espaços), `false` (padrão) para o espaço isolado atual.


### <a id="bulk-operations"></a>Operações em Lote (Bulk Operations)

ToStore fornece interfaces especializadas de processamento em lote, otimizadas para alto rendimento de dados. Essas interfaces utilizam distribuição de tarefas em paralelo e escalonamento time-slicing para garantir a responsividade da interface do usuário durante operações de gravação intensivas.

| Método | Propósito Principal | Requisitos de Dados | Características |
| :--- | :--- | :--- | :--- |
| `batchInsert` | Inserir registros em lote | Deve conter todos os campos não nulos | Inserção pura, desempenho máximo |
| `batchUpsert` | Sincronização Inteligente (Upsert) | **Deve conter todos os campos não nulos** | Sincronização completa, identificado por chave primária ou campo único |
| `batchUpdate` | Atualizar registros em lote | **Chave primária ou campo único** + Campos para atualizar | Atualizações parciais para registros existentes |

- **Inserção em lote (batchInsert)**
  ```dart
  await db.batchInsert('users', [
    {'username': 'user1', 'email': '1@ex.com'},
    {'username': 'user2', 'email': '2@ex.com'},
  ]);
  ```

- **Sincronização inteligente em lote (batchUpsert)**
  Identifica automaticamente "Inserir" ou "Atualizar" com base na chave primária ou campos únicos. Comum para sincronização completa de dados.
  > [!IMPORTANT]
  > **Requisitos de dados**: Como uma inserção pode ser acionada, o `batchUpsert` exige que cada registro contenha todos os campos não nulos (`nullable: false`).

- **Atualização em lote de alto desempenho (batchUpdate)**
  Especificamente para atualizar registros existentes. Cada registro deve incluir uma chave primária ou campo único como identificador, junto com os campos a serem modificados.
  > [!TIP]
  > **Atualizações parciais**: O `batchUpdate` altera apenas os campos fornecidos e não exige todos os campos não nulos, o que o torna ideal para atualizações incrementais.
  ```dart
  await db.batchUpdate('users', [
    {'username': 'john', 'age': 27}, // Identificar por campo único 'username' e atualizar 'age'
    {'id': '1002', 'status': 'active'}, // Também pode usar a chave primária diretamente
  ]);
  ```

> [!TIP]
> Você pode definir `allowPartialErrors: true` para garantir que falhas em registros individuais (por exemplo, violação de restrição única) não rejeitem toda a operação em lote.


### <a id="recovery-durability"></a>Garantia de recuperação de gravação (Recovery Durability)

O ToStore permite controlar com flexibilidade o nível de autorrecuperação no **momento do retorno do resultado da operação de gravação (conclusão do `await`)**:

| Nível | Garantia de recuperação na resposta | Casos de uso e características |
| :--- | :--- | :--- |
| **`RecoveryDurability.standard`**<br>*(Recomendado padrão)* | **À prova de falhas antes de responder** | Protegido contra travamentos do aplicativo, exceções não capturadas e encerramento de processos por OOM do sistema operacional. Equilibra rendimento altíssimo com segurança diária. |
| **`RecoveryDurability.durable`** | **À prova de corte de energia antes de responder** | Persistência física forçada no armazenamento antes de retornar. Garante recuperação autorrecuperável completa mesmo em caso de queda de energia repentina ou kernel panic. Ideal para transações financeiras e auditorias críticas. |
| **`RecoveryDurability.async`** | **Rendimento máximo (salvamento assíncrono)** | Enfileira em memória e retorna imediatamente; após o retorno, para pequenos volumes de dados geralmente existe apenas uma janela de perda **extremamente breve de poucos milissegundos**. Ideal para logs massivos e métricas. |

> [!NOTE]
> Gravações rotineiras já possuem garantia de recuperação antes de retornar (padrão: `RecoveryDurability.standard`), e o mecanismo gerencia automaticamente o flush em grandes alterações de esquema, `backup()` e `close()`. **Não** chame `db.flush()` após operações normais de insert/update/delete ou KV; se precisar de proteção contra queda de energia em uma gravação, use `durability: RecoveryDurability.durable`.

#### 1. Configuração global padrão
Configure o nível de recuperação padrão para toda a instância em `DataStoreConfig`:
```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    defaultRecoveryDurability: RecoveryDurability.standard, // Padrão: à prova de falhas antes de responder
  ),
);
```

#### 2. Substituição por operação
Todas as gravações em tabelas estruturadas, operações em lote, atualizações/exclusões encadeadas e o **armazenamento Chave-Valor (KV)** suportam especificação individual por meio do parâmetro opcional `durability`:

```dart
// 1. Operações em tabelas estruturadas
await db.insert('orders', orderData, durability: RecoveryDurability.durable); // Pedido crítico: à prova de corte de energia
await db.batchInsert('logs', logList, durability: RecoveryDurability.async); // Logs massivos: assíncrono ultrarrápido

// 2. Atualizações e exclusões encadeadas
await db.update('users', {'status': 'active'})
  .where('id', '=', userId)
  .durability(RecoveryDurability.durable);

// 3. Armazenamento Chave-Valor (KV)
await db.setValue('token', tokenVal, durability: RecoveryDurability.standard);
await db.kv.set('session_id', 'xyz', durability: RecoveryDurability.async);
await db.kv.setMany(settingsMap, durability: RecoveryDurability.durable);
```


### <a id="hybrid-advanced"></a>Vetores, texto completo e recuperação híbrida

A busca de texto completo BM25, a busca vetorial densa (busca de similaridade dos vizinhos mais próximos aproximados) e a recuperação neural esparsa compartilham a mesma cadeia de consulta (`matchText` / `matchVector` / `matchSparse`), oferecendo busca híbrida unificada sem precisar de um banco de dados vetorial nem de um mecanismo de texto completo separado. Combine-as com predicados estruturados na mesma cadeia, ou funda vários ramos de recall (`weightedScore` ou Reciprocal Rank Fusion, RRF) para fluxos de RAG com LLM, memória de agentes e bases de conhecimento locais. Pontuações e diagnósticos de canal retornam em `QueryResult.retrieval`, alinhados 1:1 com as linhas de `data`. Quando só precisa de chaves primárias e pontuações, prefira `.select(['id'])` (ou o nome do campo PK) para o motor pular a hidratação de linhas completas — senão a recuperação híbrida materializa registros inteiros (incluindo embeddings grandes) e o throughput pode cair drasticamente. Para ANN dedicado sem filtros ou fusão, `db.vectorSearch(...)` retorna `List<VectorSearchResult>` (chave primária + pontuação) com o mesmo caminho central de busca.

**Qual índice usar**:

| Índice | Melhor em | Cenários típicos |
| :--- | :--- | :--- |
| Índice comum (B-tree) | Igualdade / prefixo / intervalo de campo | Filtros de status, PK/FK, ordenação e joins |
| Índice de texto completo (BM25, `IndexType.text`) | Acertos de palavra/termo no texto (sem embedding) | Busca in-app, memória de agentes, canal exato de termos para RAG |
| Índice vetorial denso (`IndexType.vector`) | Busca de similaridade semântica e paráfrase | Busca semântica, busca vetorial, vizinhos RAG gerais |
| Índice sparse neural (`IndexType.sparse`) | Semântica sparse ponderada, mais interpretável | Recuperação sparse; misturar com texto completo / denso |
| Híbrido (vários caminhos em uma cadeia) | Correspondência precisa de palavras-chave + cobertura semântica | RAG com LLM em produção, bases de conhecimento locais e busca híbrida |

**Visibilidade de busca**: Após insert/update/delete bem-sucedido, índices comuns, de texto completo e esparsos ficam imediatamente pesquisáveis. A visibilidade da busca vetorial é controlada por `ReadConsistency` (`consistency` por consulta, ou globalmente via `DataStoreConfig.defaultVectorReadConsistency`, padrão `auto`): após escritas pouco frequentes ou pequenas, novos vetores continuam imediatamente pesquisáveis; durante escritas sustentadas de alta frequência ou lotes grandes, `auto` prioriza o throughput de busca e os novos dados ficam visíveis após a sincronização em segundo plano. Use `strong` quando cada escrita recente deve ser imediatamente pesquisável, ou `eventual` para buscar apenas dados de índice já sincronizados.

```dart
await db.createTables([
  const TableSchema(
    name: 'documents',
    primaryKeyConfig: PrimaryKeyConfig(
      name: 'id',
      type: PrimaryKeyType.timestampBased,
    ),
    fields: [
      FieldSchema(name: 'content', type: DataType.text, nullable: false),
      FieldSchema(
        name: 'category',
        type: DataType.text,
        nullable: false,
        createIndex: true,
      ),
      FieldSchema(
        name: 'features',
        type: DataType.sparse, // Neural sparse vector
        nullable: false,
      ),
      FieldSchema(
        name: 'embedding',
        type: DataType.vector, // Dense vector
        nullable: false,
        vectorConfig: VectorFieldConfig(
          dimensions: 128, // Written and queried vectors must match this width
        ),
      ),
    ],
    indexes: [
      IndexSchema(fields: ['content'], type: IndexType.text), // Índice de texto completo (lexical)
      IndexSchema(fields: ['features'], type: IndexType.sparse), // Neural sparse index
      IndexSchema(
        fields: ['embedding'],
        type: IndexType.vector, // Dense vector index
        vectorConfig: VectorIndexConfig(
          indexType: VectorIndexType.ngh, // NGH: ToStore built-in dense index
          distanceMetric: VectorDistanceMetric.cosine,
        ),
      ),
    ],
  ),
]);

final queryVector =
    VectorData.fromList(List.generate(128, (i) => i * 0.01));
final querySparse = SparseVectorData.fromMap({12: 0.8, 45: 0.6, 90: 0.3});

// 1) Busca de texto completo (tokenização multilíngue integrada; nenhum tokenizador ou dicionário externo necessário)
//    - TextQuery.text: busca em texto livre (ex. caixa de busca); o motor tokeniza
//      automaticamente e combina tokens via `operator` (`or` padrão / `and`)
final textHits = await db
    .query('documents')
    .select(['id'])
    .matchText('content', TextQuery.text('distributed kernel storage'))
    .limit(5);

//    - TextQuery.terms / termsWeighted: correspondência exata por unidade (cada entrada deve
//      corresponder como unidade inteira — ideal para palavras-chave exatas, versões, símbolos ou pesos)
final exactHits = await db
    .query('documents')
    .select(['id'])
    .matchText('content', TextQuery.terms(['ToStore-v3.6.5', 'C++']))
    .limit(5);

// 2) Neural sparse retrieval
final sparseHits = await db
    .query('documents')
    .select(['id'])
    .matchSparse('features', querySparse, minScore: 0.30)
    .limit(5);

// 3) Dense vector ANN (default searchDepth = 50)
final result = await db
    .query('documents')
    .select(['id'])
    .matchVector('embedding', queryVector, minScore: 0.40)
    .limit(5);

for (var i = 0; i < result.data.length; i++) {
  final record = result.data[i];
  final entry = result.retrieval?.entries[i];
  print('pk=${record['id']}, score=${entry?.score}, '
      'rawScore=${entry?.rawScore}, distance=${entry?.meta?['distance']}');
}

// 4) Structured filter + vector (AND)
final filtered = await db
    .query('documents')
    .whereEqual('category', 'tech')
    .matchVector('embedding', queryVector, minScore: 0.40)
    .limit(5);

// 5) Multi-way fusion: text + sparse + vector (default weightedScore)
final fused = await db
    .query('documents')
    .matchText('content', TextQuery.text('distributed storage'), weight: 0.4)
    .matchSparse('features', querySparse, weight: 0.3, minScore: 0.20)
    .matchVector('embedding', queryVector, weight: 0.6, minScore: 0.40)
    .limit(10);
print('fusion=${fused.retrieval?.fusionMethod}'); // weightedScore

// Opt into rank-only fusion (relative scores — not absolute relevance bands)
final fusedRrf = await db
    .query('documents')
    .matchText('content', TextQuery.text('distributed storage'), weight: 0.4)
    .matchVector('embedding', queryVector, weight: 0.6, minScore: 0.40)
    .fusionMethod(RetrievalFusionMethod.rrf)
    .limit(10);
print('fusion=${fusedRrf.retrieval?.fusionMethod}'); // rrf

// Dedicated ANN (PK + score only; no query chain / fusion)
final ann = await db.vectorSearch(
  'documents',
  fieldName: 'embedding',
  queryVector: queryVector,
  topK: 5,
  minScore: 0.40,
);
```

**Mapeamento canal / esquema**:

| Canal | Tipo de campo | Índice | API de consulta | Valor de consulta |
| :--- | :--- | :--- | :--- | :--- |
| Texto completo (lexical) | `DataType.text` | `IndexType.text` | `matchText` / `orMatchText` | `TextQuery.text` / `terms` / `termsWeighted` |
| Neural esparso | `DataType.sparse` | `IndexType.sparse` | `matchSparse` / `orMatchSparse` | `SparseVectorData` |
| Vetor denso | `DataType.vector` | `IndexType.vector` | `matchVector` / `orMatchVector` | `VectorData`, etc. |

**Configuração de vetores densos** (`VectorFieldConfig`, `VectorIndexConfig`):

- `dimensions`: deve corresponder à largura real do embedding gravado
- `indexType`: identificador opaco do algoritmo denso; atualmente `ngh`
- `distanceMetric`: métrica de similaridade no índice (construção e busca); `cosine` é comum para embeddings semânticos, `l2` para distância euclidiana e `innerProduct` para produto escalar. Após gravar dados, alterá-la geralmente exige reconstruir o índice vetorial.

**Parâmetros de recuperação encadeada** (cada `match*` / `orMatch*`, mais `limit` na cadeia):

- Texto
  - A tokenização multilíngue integrada cobre nativamente escritas separadas por espaços, CJK/Kana/Hangul e escritas do Sudeste Asiático sem espaços — nenhum tokenizador ou dicionário externo necessário.
  - `TextIndexConfig` opcional em `IndexSchema` (`textConfig`; alterações aplicam-se imediatamente a novas gravações e consultas sem reconstruir índices existentes):
    - `emitCjkUnigrams` (padrão `false`): também indexa caracteres CJK individuais dentro de sequências de vários caracteres (ative apenas quando precisar de busca por caractere CJK único; caracteres isolados são sempre indexados)
    - `foldDiacritics` (padrão `false`): normaliza acentos e diacríticos latinos para letras base ASCII (ex.: `café` → `cafe`, `über` → `uber`)
  - `TextQuery.text(String)` — **Busca em texto livre** (ex. caixa de busca): o motor tokeniza automaticamente e busca via `operator` (`or` padrão: qualquer token ordenado por relevância; `and`: todos os tokens). Trata maiúsculas/largura total e tokens com símbolos/compostos comuns (`C++`, `.NET`, `AT&T`, `$100`, `alice@example.com`, `ToStore-v3.6.5`, `1920*1080`, `37°C`).
  - `TextQuery.terms(List<String>)` / `termsWeighted(List<TextTerm>)` — **Correspondência exata por unidade e ponderada**: cada entrada é tratada como uma unidade indivisível (todas as suas partes devem coincidir juntas — ideal para palavras-chave exatas, símbolos, versões ou pesos por termo como `C++`, `.NET`, `ToStore-v3.6.5`, `alice@example.com`). Múltiplas entradas combinam-se via `operator` (`or` / `and`).
  - `operator`: `or` (padrão; qualquer token/entrada) ou `and` (todo token/entrada deve coincidir, depois ordena)
- Esparso
  - `SparseVectorData` / `SparseVectorData.fromMap(...)`: vetor de consulta esparso
  - Pesos do lado do documento devem preferencialmente cair em `(0, 1]`
- Vetor
  - `field` / `vector`: campo alvo e vetor de consulta
  - `searchDepth`: `>= 1`, padrão `50`; valores maiores costumam aumentar o recall e a latência; vizinho mais próximo aproximado — **não** é um recall@K garantido
  - `distanceThreshold`: teto de distância
  - `consistency`: `ReadConsistency` (`auto` / `strong` / `eventual`); omitir → `DataStoreConfig.defaultVectorReadConsistency`
- Compartilhados
  - `weight`: peso de fusão multi-caminho; padrão `1.0`
  - `minScore`: piso de relevância
  - `limit`: número de resultados (topK)
  - `.fusionMethod(...)`: multi-caminho padrão `weightedScore`; comutável para `rrf`

**Notas de resultado e pontuação** (`QueryResult` / `VectorSearchResult`):

- Os registros de negócio ficam em `data`; pontuações e info de canal em `retrieval.entries`, alinhados **1:1** com `data`. Se só precisa de chaves primárias e pontuações, prefira `.select(['id'])`.
- `score` (pontuação de relevância normalizada, `0.0 ~ 1.0`): relevância unificada para texto, esparso e vetor (`maior` = mais relevante). Match exato de vetor atinge `1.0`. Use `minScore` para manter acertos fortes e descartar fracos. A fusão multi-caminho padrão `weightedScore` preserva um acerto forte de canal único; texto e esparso permanecem em `[0.0, 1.0)`.
- `rawScore`: métrica física não normalizada — cosseno / produto escalar / L2 / impacto de texto. Use `rawScore` / `distance` quando precisar da métrica subjacente.
- `entry.meta['distance']`: distância ANN em canais vetoriais (`menor` = mais próximo).
- `retrieval.fusionMethod`: `null` no recall de canal único; multi-caminho padrão `weightedScore` (comutável via `.fusionMethod(RetrievalFusionMethod.rrf)`).
- O `db.vectorSearch(...)` de nível superior retorna `List<VectorSearchResult>` (`primaryKey` / `score` / `rawScore` / `distance`) para ANN dedicado. O `minScore` opcional usa o mesmo piso de relevância que `matchVector` (pode retornar menos que `topK`).

**Pontuação de relevância (`score`) e linha de base de limiares** (canal único e multi-caminho `weightedScore`; não para `rrf`). Para embeddings típicos (**dimensões ≥ 128**); em dimensões menores vizinhos fracos podem pontuar alto — eleve `minScore` ou use `rawScore` se necessário:

| Pontuação de relevância (`score`) | Significado base e cenários típicos |
| :--- | :--- |
| `>= 0.85` | Mesma entidade (verificação facial, biometria, deduplicação exata) |
| `>= 0.70` | Match semântico de alta confiança (fatos centrais, Q&A precisa) |
| `>= 0.40` | Relevância semântica básica (RAG geral, anti-alucinação em bases de conhecimento) |
| `>= 0.30` | Recall inicial amplo (descoberta fuzzy, pool pré-rerank) |
| `< 0.30` | Associação fraca ou ruído de fundo |

Configure o `minScore` do canal conforme precisar descartar acertos de baixa relevância.


### <a id="ttl-config"></a>TTL em nível de tabela (expiração automática baseada em tempo)

Para logs, telemetria, eventos e outros dados que devem expirar com o tempo, você pode definir o TTL em nível de tabela por meio de `ttlConfig`. O mecanismo limpará automaticamente os registros expirados em segundo plano:

```dart
const TableSchema(
  name: 'event_logs',
  fields: [
    FieldSchema(
      name: 'created_at',
      type: DataType.datetime,
      nullable: false,
      createIndex: true,
      defaultValueType: DefaultValueType.currentTimestamp,
    ),
  ],
  ttlConfig: TableTtlConfig(
    ttlMs: 7 * 24 * 60 * 60 * 1000, // Manter por 7 dias
    // Obrigatório para tabelas novas / ao ativar TTL pela primeira vez:
    // 1) DataType.datetime  2) nullable: false
    // 3) DefaultValueType.currentTimestamp
    sourceField: 'created_at',
  ),
);
```

### <a id="capacity-eviction"></a>Evicção por capacidade (FIFO / LRU)

Limita quantos registros uma tabela mantém por contagem e/ou tamanho aproximado. Independente do TTL — ambos podem ser usados juntos. O excedente é removido automaticamente em segundo plano.

```dart
// FIFO (padrão): remover os mais antigos pela chave primária.
// Não defina sourceField (exceto PrimaryKeyType.none).
capacityConfig: CapacityConfig(
  maxEntries: 10000,
  // maxBytes: 50 * 1024 * 1024, // limite de tamanho opcional
  policy: CapacityEvictionPolicy.fifo,
),

// LRU: sourceField obrigatório (datetime, non-null, currentTimestamp).
// Atualize o campo quando o registro deve contar como usado recentemente.
capacityConfig: CapacityConfig(
  maxEntries: 10000,
  policy: CapacityEvictionPolicy.lru,
  sourceField: 'last_active_at',
),
```

- Defina pelo menos um de `maxEntries` / `maxBytes`.
- FIFO + `PrimaryKeyType.none` também exige `sourceField` (mesmas regras datetime).

Também é possível ativar, alterar ou desativar a evicção por capacidade em uma tabela existente em tempo de execução (sem reabrir o banco):

```dart
// Ativar / atualizar
await db.updateSchema('recent_events').setCapacityConfig(
  CapacityConfig(
    maxEntries: 10000,
    policy: CapacityEvictionPolicy.lru,
    sourceField: 'last_active_at',
  ),
);

// Desativar (mantém as linhas; para exclusões por capacidade)
await db.updateSchema('recent_events').disableCapacity();
```

A capacidade KV é definida ao abrir o banco via `DataStoreConfig` (não em cada `kv.set`):
- `kvCapacityConfig`: limite de chaves do **espaço atual**
- `globalKvCapacityConfig`: limite do KV **global**
- Mesma forma do `CapacityConfig` de tabela, sem `sourceField`

```dart
final db = await ToStore.open(
  dbPath: '...',
  config: DataStoreConfig(
    kvCapacityConfig: CapacityConfig(
      maxEntries: 5000,
      policy: CapacityEvictionPolicy.lru,
    ),
    globalKvCapacityConfig: CapacityConfig(
      maxEntries: 2000,
      policy: CapacityEvictionPolicy.fifo,
    ),
  ),
);
```

### Armazenamento Inteligente (Upsert)
ToStore decide se deve atualizar ou inserir com base na chave primária ou campo único incluído em `data`. `where` não é suportado aqui; o alvo do conflito é determinado pelos próprios dados.

```dart
// Por chave primária
final result = await db.upsert('users', {
  'id': 1,
  'username': 'john',
  'email': 'john@example.com',
});

// Por campo único (o registro deve conter todos os campos participantes de uma restrição única mais os campos obrigatórios)
await db.upsert('users', {
  'username': 'john',
  'email': 'john@example.com',
  'age': 26,
});

// Batch upsert (suporta modo atômico ou modo de sucesso parcial)
// allowPartialErrors: true significa que algumas linhas podem falhar enquanto outras ainda têm sucesso
final batchResult = await db.batchUpsert('users', [
  {'username': 'a', 'email': 'a@example.com'},
  {'username': 'b', 'email': 'b@example.com'},
], allowPartialErrors: true);
```


### <a id="query-advanced"></a>Consultas Avançadas

ToStore fornece uma API de consulta declarativa encadeada com manipulação flexível de campos e relacionamentos complexos com várias tabelas.

#### 1. Seleção de campo (`select`)
O método `select` especifica quais campos são retornados. Se você não chamar, todos os campos serão retornados por padrão.
- **Aliases**: suporta sintaxe `field as alias` (sem distinção entre maiúsculas e minúsculas) para renomear chaves no conjunto de resultados
- **Campos qualificados de tabela**: em junções de múltiplas tabelas, `table.field` evita conflitos de nomenclatura
- **Mistura de agregação**: objetos `Agg` podem ser colocados diretamente dentro da lista `select`

```dart
final results = await db.query('orders')
    .select([
      'orders.id',
      'users.name as customer_name',
      'orders.amount',
      Agg.count('id', alias: 'total_items')
    ])
    .join('users', 'orders.user_id', '=', 'users.id')
    .where('orders.amount', '>', 1000)
    .limit(20);
```

#### 2. Associações (`join`)
Suporta `join` padrão (junção interna), `leftJoin` e `rightJoin`.

#### 3. Junções inteligentes baseadas em chave estrangeira (recomendado)
Se `foreignKeys` estiver definido corretamente em `TableSchema`, você não precisará escrever à mão as condições de junção. O mecanismo pode resolver relacionamentos de referência e gerar automaticamente o caminho JOIN ideal.

- **`joinReferencedTable(tableName)`**: junta-se automaticamente à tabela pai referenciada pela tabela atual
- **`joinReferencingTable(tableName)`**: une automaticamente tabelas filhas que fazem referência à tabela atual

```dart
// Assume posts defines a foreign key to users
final posts = await db.query('posts')
    .joinReferencedTable('users') // Automatically resolves to ON posts.user_id = users.id
    .select(['posts.title', 'users.username'])
    .limit(20);
```

---

### <a id="aggregation-stats"></a>Agregação, agrupamento e estatísticas (Agg e GroupBy)

#### 1. Agregação (`Agg` fábrica)
Funções agregadas calculam estatísticas em um conjunto de dados. Com o parâmetro `alias`, você pode personalizar os nomes dos campos de resultados.

| Método | Finalidade | Exemplo |
| :--- | :--- | :--- |
| `Agg.count(field)` | Contar registros não nulos | `Agg.count('id', alias: 'total')` |
| `Agg.sum(field)` | Valores de soma | `Agg.sum('amount', alias: 'total_price')` |
| `Agg.avg(field)` | Valor médio | `Agg.avg('score', alias: 'average_score')` |
| `Agg.max(field)` | Valor máximo | `Agg.max('age')` |
| `Agg.min(field)` | Valor mínimo | `Agg.min('price')` |

> [!TIP]
> **Dois estilos de agregação comuns**
> 1. **Métodos de atalho (recomendados para métricas únicas)**: chame diretamente na cadeia e recupere o valor calculado imediatamente.
> `num? totalAge = await db.query('users').sum('age');`
> 2. **Incorporado em `select` (para múltiplas métricas ou agrupamento)**: passe objetos `Agg` para a lista `select`.
> `final stats = await db.query('orders').select(['status', Agg.sum('amount')]).groupBy(['status']);`

#### 2. Agrupamento e filtragem (`groupBy` / `having`)
Use `groupBy` para categorizar registros e `having` para filtrar resultados agregados, semelhante ao comportamento HAVING do SQL.

```dart
final stats = await db.query('orders')
    .select([
      'status',
      Agg.sum('amount', alias: 'sum_amount'),
      Agg.count('id', alias: 'order_count')
    ])
    .groupBy(['status'])
    // having accepts a QueryCondition used to filter aggregated results
    .having(QueryCondition().where(Agg.sum('amount'), '>', 5000))
    .limit(10);
```

#### 3. Métodos de consulta auxiliares
- **`exists()` (alto desempenho)**: verifica se algum registro corresponde. Ao contrário do `count() > 0`, ele entra em curto-circuito assim que uma correspondência é encontrada, o que é excelente para conjuntos de dados muito grandes.
- **`count()`**: retorna com eficiência o número de registros correspondentes.
- **`first()`**: um método de conveniência equivalente a `limit(1)` e retornando a primeira linha diretamente como `Map`.
- **`distinct([fields])`**: desduplica resultados. Se `fields` forem fornecidos, a exclusividade será calculada com base nesses campos.

```dart
// Efficient existence check
if (await db.query('users').whereEqual('email', 'test@test.com').exists()) {
  print('Email is already registered');
}

// Get a deduplicated city list
final cities = await db.query('users').distinct(['city']);
```

#### <a id="query-condition"></a>4. Lógica Complexa com `QueryCondition`
`QueryCondition` é a principal ferramenta do ToStore para lógica aninhada e construção de consultas entre parênteses. Quando simples chamadas `where` encadeadas não são suficientes para expressões como `(A AND B) OR (C AND D)`, esta é a ferramenta a ser usada.

- **`condition(QueryCondition sub)`**: abre um grupo aninhado `AND`
- **`orCondition(QueryCondition sub)`**: abre um grupo aninhado `OR`
- **`or()`**: altera o próximo conector para `OR` (o padrão é `AND`)

##### Exemplo 1: Condições OR mistas
SQL equivalente: `WHERE is_active = true AND (role = 'admin' OR fans >= 1000)`

```dart
final subGroup = QueryCondition()
    .whereEqual('role', 'admin')
    .or()
    .whereGreaterThanOrEqualTo('fans', 1000);

final results = await db.query('users')
    .whereEqual('is_active', true)
    .condition(subGroup);
```

##### Exemplo 2: fragmentos de condição reutilizáveis
Você pode definir fragmentos de lógica de negócios reutilizáveis uma vez e combiná-los em consultas diferentes:

```dart
final hotUser = QueryCondition().whereGreaterThan('fans', 5000);
final recentLogin = QueryCondition().whereGreaterThan('last_login', '2024-01-01');

final targetUsers = await db.query('users')
    .condition(hotUser)
    .condition(recentLogin);
```


#### <a id="streaming-query"></a>5. Consulta de streaming
Adequado para conjuntos de dados muito grandes quando você não deseja carregar tudo na memória de uma só vez. Os resultados podem ser processados ​​à medida que são lidos.

```dart
db.streamQuery('users').listen((data) {
  print('Processing one record: $data');
});
```

#### <a id="reactive-query"></a>6. Consulta reativa
O método `watch()` permite monitorar os resultados da consulta em tempo real. Ele retorna um `Stream` e executa novamente a consulta automaticamente sempre que os dados correspondentes são alterados na tabela de destino.
- **Debounce automático**: o debounce inteligente integrado evita explosões redundantes de consultas
- **Sincronização de UI**: funciona naturalmente com Flutter `StreamBuilder` para listas de atualização ao vivo

```dart
// Simple listener
db.query('users').whereEqual('is_online', true).watch().listen((users) {
  print('Online user count changed: ${users.length}');
});

// Flutter StreamBuilder integration example
// Local UI refreshes automatically when data changes
StreamBuilder<List<Map<String, dynamic>>>(
  stream: db.query('messages').orderByDesc('id').limit(50).watch(),
  builder: (context, snapshot) {
    if (snapshot.hasData) {
      return ListView.builder(
        itemCount: snapshot.data!.length,
        itemBuilder: (context, index) => MessageTile(snapshot.data![index]),
      );
    }
    return CircularProgressIndicator();
  },
)
```

---

### <a id="query-cache"></a>Cache manual de resultados de consulta (opcional)

> [!IMPORTANT]
> **O ToStore já inclui internamente um cache LRU inteligente e eficiente de vários níveis.**
> **O gerenciamento manual de cache de rotina não é recomendado.** Considere-o apenas em casos especiais:
> 1. Varreduras completas caras em dados não indexados que raramente mudam
> 2. Requisitos persistentes de latência ultrabaixa, mesmo para consultas não intensas

- `useQueryCache([Duration? expiry])`: habilite o cache e opcionalmente defina uma expiração
- `noQueryCache()`: desabilita explicitamente o cache para esta consulta
- `clearQueryCache()`: invalida manualmente o cache para este padrão de consulta

```dart
final results = await db.query('heavy_table')
    .where('non_indexed_field', '=', 'value')
    .useQueryCache(const Duration(minutes: 10)); // Manual acceleration for a heavy query only
```


### <a id="query-pagination"></a>Consulta e Paginação Eficiente

> [!TIP]
> **Especifique sempre o `limit` como tamanho da página**: É altamente recomendável sempre especificar o `limit` em suas consultas. Se omitido, o mecanismo limitará por padrão para 1.000 registros para evitar a consulta de muitos dados de uma só vez.

O ToStore oferece suporte a paginação em modo duplo. Para rolagem de listas ou carregamento infinito, recomendamos fortemente o uso da **paginação por cursor integrada e contínua**; para saltar para páginas específicas, a paginação básica é suficiente:

#### 1. Paginação Básica (Modo Offset)
Adequado para cenários onde o volume de dados é pequeno (por exemplo, abaixo de 10k) ou quando você precisa saltar para uma página específica com precisão.

```dart
final result = await db.query('users')
    .orderByDesc('created_at')
    .offset(40) // Pular as primeiras 40 linhas
    .limit(20); // Obter 20 linhas
```
> [!TIP]
> Quando o `offset` se torna muito grande, o banco de dados deve escanear e descartar uma grande quantidade de registros, e o desempenho cai linearmente. Para paginação profunda ou conjuntos de dados maiores, recomenda-se usar o **Modo Cursor**.

#### 2. Paginação por Cursor (Modo Cursor - Recomendado)
Ideal para conjuntos de dados massivos e rolagem infinita. Ao registrar a posição inicial do fluxo de dados da página atual, ele se posiciona diretamente nessa localização durante a paginação (seek), evitando escanear e descartar dados históricos, e mantendo a velocidade da paginação profunda sempre constante.

* **Gerenciamento Automático**: Defina um limite para o tamanho da página e simplesmente chame `next()` ou `prev()` para as páginas subsequentes para obter um excelente desempenho de paginação de forma simples e rápida.
* **Deslocamento do Ponto de Partida**: Suporta a combinação com `.offset(N)` na consulta inicial para localizar a janela de início, após a qual a chamada a `next()` busca diretamente as páginas subsequentes.

```dart
// 1. Iniciar consulta inicial
final page1 = await db.query('users')
    .orderByDesc('id')
    .limit(20);

// 2. Buscar a próxima página
if (page1.hasMore) {
  final page2 = await page1.next(); 
  print('Quantidade de itens na próxima página: ${page2.data.length}');
  
  // 3. Buscar a página anterior
  if (page2.hasPrev) {
    final prevPage = await page2.prev();
    print('Dados da página anterior: ${prevPage.data}');
  }
}
```

##### Cenário Avançado: Paginação por Token Sem Estado (Token-based Cursor)
Para a paginação cotidiana no app, prefira `next()` / `prev()` acima. Use tokens de cursor apenas em APIs cliente-servidor ou ao serializar o estado de paginação entre processos/redes:
* A consulta inicial retorna as strings `nextCursorToken` e `prevCursorToken`.
* A consulta seguinte passa o token via `.cursor(token)` para seek.
* **Nota**: `cursor` e `offset` são mutuamente exclusivos; definir um limpa o outro.


```dart
// Consulta inicial (por exemplo, no lado do servidor API)
final page1 = await db.query('users')
    .orderByDesc('id')
    .limit(20);

final String? nextToken = page1.nextCursorToken; // Serializar e retornar este token para o cliente

// Quando o cliente solicita a próxima página com o token:
if (nextToken != null) {
  final page2 = await db.query('users')
      .orderByDesc('id')
      .limit(20)
      .cursor(nextToken); // Passar o token para se posicionar e ler com precisão
}
```

| Recurso | Modo Offset | Modo Cursor |
| :--- | :--- | :--- |
| **Desempenho da Consulta** | Degrada à medida que as páginas aumentam | Velocidade constante para paginação profunda |
| **Melhor para** | Conjuntos de dados menores, saltos de página exatos | **Conjuntos de dados massivos, rolagem infinita** |
| **Consistência sob alterações** | Alterações de dados podem causar linhas duplicadas ou ignoradas | Evita duplicados e omissões causados por alterações de dados |


### <a id="query-peek"></a>Sonda de memória e recuperação síncrona (peek)

Para cenários com requisitos extremos de throughput e latência, o ToStore oferece a série `peek` de recuperação sincrônica puramente em memória, absorvendo leituras quentes em rajada diretamente no processo: **dispositivos edge** podem sustentar milhões de leituras por segundo; **servidores** com hardware mais forte podem atingir dezenas de milhões por máquina (consulte [Benchmarks](#performance)).

> [!NOTE]
> **Somente cache em memória**: `peek` é um bypass puro em memória sem agendamento. Em caso de falha de cache, retorna vazio/`null` imediatamente; o motor não realiza E/S de arquivo síncrona (evitando bloqueio do loop de eventos sob alta concorrência). Para resultados persistentes completos, use `await query()` na aplicação.

#### Métodos peek
| Método | Tipo de retorno | Descrição |
| :--- | :--- | :--- |
| `peekFirst()` | `Map<String, dynamic>?` | Registro único; retorna `null` em falha de cache |
| `peek()` | `QueryResult<T>` | `QueryResult` com lista `data` e metadados de paginação (`hasMore`, cursores, etc.); dados apenas com acerto de cache |
| `peekExists()` | `bool` | Verifica sincronicamente se existe registro correspondente no cache |
| `peekCount()` | `int` | Conta sincronicamente registros correspondentes no cache |
| `result.peekNext()` | `QueryResult<T>` | Próxima página síncrona quando o resultado paginado está em cache |
| `result.peekPrev()` | `QueryResult<T>` | Página anterior síncrona quando o resultado paginado está em cache |

#### Melhor prática: sonda de memória primeiro (Peek-Through)
```dart
// Registro único: sonda de memória primeiro, consulta assíncrona padrão se falhar
final q = db.query('users').where('id', '=', userId);
final user = q.peekFirst() ?? await q.first();

// Consulta paginada com sonda
final listQ = db.query('users').orderByDesc('id').limit(20);
var page = listQ.peek();
if (page.data.isEmpty) page = await listQ;

if (page.hasMore) {
  final next = page.peekNext(); // acerto de cache: troca de página síncrona
  if (next.data.isEmpty) await page.next();
}
```

#### Sonda KV (`db.kv`)

| Método | Equivalente async | Descrição |
| :--- | :--- | :--- |
| `peekGet(key)` | `get(key)` | Sonda pontual em memória; chaves expiradas → `null` |
| `peekExists(key)` | `exists(key)` | Verificação de existência em memória |
| `db.kv.query().peek()` | `await db.kv.query()` | Sonda paginada (prefixo / ordenação / limit) |
| `db.kv.query().peekFirst()` | `await db.kv.query().first()` | Sonda do primeiro registro |

```dart
// Ponto: sonda primeiro, async em fallback
final theme = db.kv.peekGet('theme', isGlobal: true) ?? await db.kv.get('theme', isGlobal: true);

// Sonda KV paginada
var page = db.kv.query().prefix('setting_').limit(20).peek();
if (page.data.isEmpty) page = await db.kv.query().prefix('setting_').limit(20);
```

> [!TIP]
> **Recomendação**: Consultas assíncronas padrão (`await query()`) usam agendamento de eventos para estabilidade de longo prazo e equidade multitarefa; 100k+ QPS são suficientes para a maioria das cargas. A série `peek` é projetada para picos extremos de leitura quente em milhões/dezenas de milhões de QPS por máquina.


### <a id="foreign-keys"></a>Chaves Estrangeiras e Cascata

As chaves estrangeiras garantem a integridade referencial e permitem configurar atualizações e exclusões em cascata. Os relacionamentos são validados na gravação e na atualização. Se as políticas em cascata estiverem habilitadas, os dados relacionados serão atualizados automaticamente, reduzindo o trabalho de consistência no código do aplicativo.

```dart
await db.createTables([
  const TableSchema(
    name: 'users',
    primaryKeyConfig: PrimaryKeyConfig(name: 'id'),
    fields: [
      FieldSchema(name: 'username', type: DataType.text, nullable: false),
    ],
  ),
  TableSchema(
    name: 'posts',
    primaryKeyConfig: const PrimaryKeyConfig(name: 'id'),
    fields: [
      const FieldSchema(name: 'title', type: DataType.text, nullable: false),
      const FieldSchema(name: 'user_id', type: DataType.integer, nullable: false),
      const FieldSchema(name: 'content', type: DataType.text),
    ],
    foreignKeys: [
        ForeignKeySchema(
          name: 'fk_posts_user',
          fields: ['user_id'],              // Field in the current table
          referencedTable: 'users',         // Referenced table
          referencedFields: ['id'],         // Referenced field
          onDelete: ForeignKeyCascadeAction.cascade,  // Delete posts automatically when the user is deleted
          onUpdate: ForeignKeyCascadeAction.cascade,  // Cascade updates
        ),
    ],
  ),
]);
```


### <a id="query-operators"></a>Operadores de consulta

Todas as condições `where(field, operator, value)` suportam os seguintes operadores (sem distinção entre maiúsculas e minúsculas):

| Operador | Descrição | Exemplo / Desempenho |
| :--- | :--- | :--- |
| `=` | Igual | `where('status', '=', 'val')` — **[Recomendado]** Busca por índice (Seek) |
| `!=`, `<>` | Diferente | `where('role', '!=', 'val')` — **[Cuidado]** Varredura completa da tabela |
| `>` , `>=`, `<`, `<=` | Comparação | `where('age', '>', 18)` — **[Recomendado]** Varredura por índice |
| `IN` | Na lista | `where('id', 'IN', [...])` — **[Recomendado]** Busca por índice (Seek) |
| `NOT IN` | Não está na lista | `where('status', 'NOT IN', [...])` — **[Cuidado]** Varredura completa da tabela |
| `BETWEEN` | Intervalo | `where('age', 'BETWEEN', [18, 65])` — **[Recomendado]** Varredura por índice |
| `LIKE` | Correspondência de padrão (`%` = qualquer caractere, `_` = caractere único) | `where('name', 'LIKE', 'John%')` — **[Cuidado]** Veja a nota abaixo |
| `NOT LIKE` | Incompatibilidade de padrões | `where('email', 'NOT LIKE', '...')` — **[Cuidado]** Varredura completa da tabela |
| `IS` | É null | `where('deleted_at', 'IS', null)` — **[Recomendado]** Busca por índice (Seek) |
| `IS NOT` | Não é null | `where('email', 'IS NOT', null)` — **[Cuidado]** Varredura completa da tabela |

### Métodos de consulta semântica (recomendado)

Recomendado para evitar sequências de operadores escritas à mão e para obter melhor assistência IDE.

#### 1. Comparação
Usado para comparações diretas numéricas ou de strings.

```dart
db.query('users').whereEqual('username', 'John');           // Equal
db.query('users').whereNotEqual('role', 'guest');          // Not equal
db.query('users').whereGreaterThan('age', 18);             // Greater than
db.query('users').whereGreaterThanOrEqualTo('score', 60);  // Greater than or equal
db.query('users').whereLessThan('price', 100);             // Less than
db.query('users').whereLessThanOrEqualTo('quantity', 10);  // Less than or equal
db.query('users').whereTrue('is_active');                  // Is true
db.query('users').whereFalse('is_banned');                 // Is false
```

#### 2. Coleção e alcance
Usado para testar se um campo está dentro de um conjunto ou intervalo.

```dart
db.query('users').whereIn('id', ['id1', 'id2']);                 // In list
db.query('users').whereNotIn('status', ['banned', 'pending']);   // Not in list
db.query('users').whereBetween('age', 18, 65);                   // In range (inclusive)
```

#### 3. Verificação de nulo
Usado para testar se um campo tem um valor.

```dart
db.query('users').whereNull('deleted_at');    // Is null
db.query('users').whereNotNull('email');      // Is not null
db.query('users').whereEmpty('nickname');     // Is null or empty string
db.query('users').whereNotEmpty('bio');       // Is not null and not empty
```

#### 4. Correspondência de padrões
Suporta pesquisa curinga no estilo SQL (`%` corresponde a qualquer número de caracteres, `_` corresponde a um único caractere).

```dart
db.query('users').whereLike('name', 'John%');                        // SQL-style pattern match
db.query('users').whereContains('bio', 'flutter');                   // Contains match (LIKE '%value%')
db.query('users').whereStartsWith('name', 'Admin');                  // Prefix match (LIKE 'value%')
db.query('users').whereEndsWith('email', '.com');                    // Suffix match (LIKE '%value')
db.query('users').whereContainsAny('tags', ['dart', 'flutter']);     // Fuzzy match against any item in the list
```

```dart
// Equivalent to: .where('age', '>', 18).where('name', 'like', '%John%')
final users = await db.query('users')
    .whereGreaterThan('age', 18)
    .whereLike('username', '%John%')
    .orderByDesc('age')
    .limit(20);
```

> [!CAUTION]
> **Guia de Desempenho de Consulta (Índice vs Varredura Completa)**
>
> Em cenários de dados em larga escala (millones de linhas ou mais), siga estes princípios para evitar atrasos na thread principal e timeouts de consulta:
>
> 1. **Otimizado por índice - [Recomendado]**:
>    *   **Métodos semânticos**: `whereEqual`, `whereGreaterThan`, `whereLessThan`, `whereIn`, `whereBetween`, `whereNull`, `whereTrue`, `whereFalse` e **`whereStartsWith`** (correspondência de prefixo).
>    *   **Operadores**: `=`, `>`, `<`, `>=`, `<=`, `IN`, `BETWEEN`, `IS null`, `LIKE 'prefix%'`.
>    *   *Explicação: Essas operações alcançam um posicionamento ultrarrápido por meio de índices. Para `whereStartsWith` / `LIKE 'abc%'`, o índice ainda pode realizar uma varredura de intervalo de prefixo.*
>
> 2. **Riscos de varredura completa - [Cuidado]**:
>    *   **Correspondência difusa**: `whereContains` (`LIKE '%val%'`), `whereEndsWith` (`LIKE '%val'`), `whereContainsAny`.
>    *   **Consultas de negação**: `whereNotEqual` (`!=`, `<>`), `whereNotIn` (`NOT IN`), `whereNotNull` (`IS NOT null`/`whereNotEmpty`).
>    *   **Incompatibilidade de padrões**: `NOT LIKE`.
>    *   *Explicação: As operações acima geralmente exigem percorrer toda a área de armazenamento de dados, mesmo que um índice tenha sido criado. Embora o impacto seja mínimo em dispositivos móveis ou pequenos conjuntos de dados, em cenários de análise de dados distribuídos ou de tamanho extra grande, elas devem ser usadas com cautela, combinadas com outras condições de índice (por exemplo, restringir dados por ID ou intervalo de tempo) e a cláusula `limit`.*

## <a id="distributed-architecture"></a>Arquitetura Distribuída

```dart
// Configure distributed nodes
final db = await ToStore.open(
  config: DataStoreConfig(
    distributedNodeConfig: const DistributedNodeConfig(
      enableDistributed: true,            // Enable distributed mode
      clusterId: 1,                       // Cluster ID
      centralServerUrl: 'https://127.0.0.1:8080',
      accessToken: 'b7628a4f9b4d269b98649129'
    )
  )
);

// Batch insert
await db.batchInsert('vector_data', [
  {'vector_name': 'face_2365', 'timestamp': DateTime.now()},
  {'vector_name': 'face_2366', 'timestamp': DateTime.now()},
  // ... efficient one-shot insertion of vector records
]);

// Stream and process large datasets
await for (final record in db.streamQuery('vector_data')
  .where('vector_name', '=', 'face_2366')
  .where('timestamp', '>=', DateTime.now().subtract(Duration(days: 30)))
  .stream) {
  // Process each result incrementally to avoid loading everything at once
  print(record);
}
```

O gerenciamento multinó fica a cargo do ToStore Server.

## <a id="primary-key-examples"></a>Exemplos de chave primária

ToStore fornece vários algoritmos de chave primária distribuídos para diferentes cenários de negócios:

- **Chave primária sequencial** (`PrimaryKeyType.sequential`): `238978991`
- **Chave primária baseada em carimbo de data/hora** (`PrimaryKeyType.timestampBased`): `1306866018836946`
- **Chave primária com prefixo de data** (`PrimaryKeyType.datePrefixed`): `20250530182215887631`
- **Chave primária de código curto** (`PrimaryKeyType.shortCode`): `9eXrF0qeXZ`

```dart
// Sequential primary key configuration example
await db.createTables([
  const TableSchema(
    name: 'users',
    primaryKeyConfig: PrimaryKeyConfig(
      type: PrimaryKeyType.sequential,
      sequentialConfig: SequentialIdConfig(
        initialValue: 10000,      // Starting value
        increment: 50,            // Step size
        useRandomIncrement: true, // Random step size to hide business volume
      ),
    ),
    fields: [/* field definitions */]
  ),
]);
```


## <a id="atomic-expressions"></a>Expressões Atômicas

O sistema de expressão fornece atualizações de campo atômico com segurança de tipo. Todos os cálculos são executados atomicamente na camada do banco de dados, evitando conflitos simultâneos:

```dart
// Simple increment: balance = balance + 100
await db.update('accounts', {
  'balance': Expr.field('balance') + Expr.value(100),
}).where('id', '=', accountId);

// Complex calculation: total = price * quantity + tax
await db.update('orders', {
  'total': Expr.field('price') * Expr.field('quantity') + Expr.field('tax'),
}).where('id', '=', orderId);

// Multi-layer parentheses: finalPrice = ((price * quantity) + tax) * (1 - discount)
await db.update('orders', {
  'finalPrice': ((Expr.field('price') * Expr.field('quantity')) + Expr.field('tax')) *
                 (Expr.value(1) - Expr.field('discount')),
}).where('id', '=', orderId);

// Use functions: price = min(price, maxPrice)
await db.update('products', {
  'price': Expr.min(Expr.field('price'), Expr.field('maxPrice')),
}).where('id', '=', productId);

// Timestamp: updatedAt = now()
await db.update('users', {
  'updatedAt': Expr.now(),
}).where('id', '=', userId);
```

**Expressões condicionais (por exemplo, diferenciando update vs insert em um upsert)**: use `Expr.isUpdate()` / `Expr.isInsert()` junto com `Expr.ifElse` ou `Expr.when` para que a expressão seja avaliada somente na atualização ou somente na inserção.

```dart
// Upsert: increment on update, set to 1 on insert
// The insert branch can use a plain literal; expressions are only evaluated on the update path
await db.upsert('counters', {
  'key': 'visits',
  'count': Expr.ifElse(
    Expr.isUpdate(),
    Expr.field('count') + Expr.value(1),
    1,
  ),
});

// Use Expr.when (single branch, otherwise null)
await db.upsert('orders', {
  'id': orderId,
  'updatedAt': Expr.when(Expr.isUpdate(), Expr.now(), otherwise: Expr.now()),
});
```

## <a id="transactions"></a>Transações

As transações garantem a atomicidade em múltiplas operações: ou tudo é bem-sucedido ou tudo é revertido, preservando a consistência dos dados.

**Características da transação**
- múltiplas operações, todas bem-sucedidas ou todas revertidas
- o trabalho inacabado é recuperado automaticamente após falhas
- operações bem-sucedidas são persistidas com segurança

```dart
// Basic transaction - atomically commit multiple operations
final txResult = await db.transaction(() async {
  // Insert a user
  await db.insert('users', {
    'username': 'john',
    'email': 'john@example.com',
    'fans': 100,
  });

  // Atomic update using an expression
  await db.update('users', {
    'fans': Expr.field('fans') + Expr.value(50),
  }).where('username', '=', 'john');

  // If any operation fails, all changes are rolled back automatically
});

if (!txResult.hasErrors) {
  print('Transação confirmada com sucesso');
} else {
  print('Transação revertida pelos seguintes motivos:');
  for (final status in txResult.statuses) {
    if (status.type != ResultType.success) {
      print(' - [$status.codeKey}] $status.message}');
    }
  }
}

// Automatic rollback on error
final txResult2 = await db.transaction(() async {
  await db.insert('users', {
    'username': 'jane',
    'email': 'jane@example.com',
  });
  throw Exception('Business logic error'); // Trigger rollback
}, rollbackOnError: true);
```


### <a id="database-maintenance"></a>Administração e Manutenção

As APIs a seguir cobrem administração de banco de dados, diagnóstico e manutenção para desenvolvimento estilo plug-in, painéis de administração e cenários operacionais:

- **Gerenciamento de mesa**
  - `createTable(schema)`: cria uma única tabela manualmente; útil para carregamento de módulo ou criação de tabela de tempo de execução sob demanda
  - `getTableSchema(tableName)`: recupera as informações do esquema definido; útil para validação automatizada ou geração de modelo de UI
  - `getTableNames({isGlobal})`: lista nomes de tabelas do inventário de schema global (tabelas de usuário). Opcional `isGlobal`: `true` só globais, `false` só não globais, omitir = ambas. Schemas não globais são compartilhados entre espaços; apenas os dados são isolados.
  - `getTableInfo(tableName)`: estatísticas de runtime (`totalRecordCount`, `totalTableDataSizeBytes`, `totalIndexDataSizeBytes`, `indexCount`, criação, se é global)
  - `clear(tableName)`: limpe todos os dados da tabela enquanto retém com segurança o esquema, os índices e as restrições de chave internas/externas
  - `dropTable(tableName)`: destrói completamente uma tabela e seu esquema; não reversível
- **Gerenciamento de espaço**
  - `currentSpaceName`: obtenha o espaço ativo atual em tempo real
  - `listSpaces()`: lista todos os espaços alocados na instância atual do banco de dados
  - `getSpaceInfo(useCache: true)`: agregados locais do espaço (`totalRecordCount`, tamanho de dados de tabela/índice). Use `useCache: false` para reconciliar a partir do meta.
  - `deleteSpace(spaceName)`: exclui um espaço específico e todos os seus dados, exceto `default` e o espaço ativo atual
- **Descoberta de instância**
  - `config`: inspeciona o instantâneo `DataStoreConfig` efetivo final da instância
  - `instancePath`: localize o diretório de armazenamento físico com precisão
  - `getVersion()` / `setVersion(version)`: controle de versão definido pelo negócio para decisões de migração em nível de aplicativo (não a versão do mecanismo)
- **Manutenção**
  - `flush(mode: FlushMode.full)`: descarrega explicitamente gravações pendentes no armazenamento (**desnecessário após gravações rotineiras** — sob o padrão `RecoveryDurability.standard`, as gravações já têm garantia de recuperação antes de retornar, e grandes alterações de esquema, `backup()` e `close()` fazem flush automaticamente; use apenas em casos raros, como após um lote com `RecoveryDurability.async`). Modos: `recovery` (mais rápido; recuperação segura contra crash do app, não contra queda de energia), `recoveryDurable` (recuperação segura contra queda de energia), `full` (padrão, mais custoso; persiste todos os dados pendentes de tabelas e índices no armazenamento físico).
  - `deleteDatabase()`: remove todos os arquivos físicos e metadados da instância atual; use com cuidado
- **Diagnóstico**
  - `db.status.memory()`: inspeciona as taxas de acertos do cache, o uso da página de índice e a alocação geral de heap
  - `db.status.space()` / `db.status.table(tableName)`: inspeciona estatísticas ao vivo e informações de integridade de espaços e tabelas
  - `db.status.config()`: inspeciona o instantâneo de configuração do tempo de execução atual
  - `db.status.migration(taskId)`: acompanhe o progresso da migração assíncrona em tempo real

```dart

final spaces = await db.listSpaces();
final tableNames = await db.getTableNames();
final spaceInfo = await db.getSpaceInfo(useCache: false);
final tableSchema = await db.getTableSchema('users');
final tableInfo = await db.getTableInfo('users');

print('spaces: $spaces');
print('tables: $tableNames');
print(spaceInfo.toJson());
print(tableSchema?.toJson());
print(tableInfo?.toJson());

// Necessário apenas em casos raros (ex.: após um lote de gravações RecoveryDurability.async)
// await db.flush(mode: FlushMode.recovery);

final memoryInfo = await db.status.memory();
final configInfo = await db.status.config();
print(memoryInfo.toJson());
print(configInfo.toJson());
```


### <a id="backup-restore"></a>Backup e restauração

Especialmente útil para importação/exportação local de usuário único, grande migração de dados offline e reversão do sistema após falha:

- **Backup (`backup`)**
  - `compress`: habilita a compactação; recomendado e ativado por padrão
  - `scope`: controla o intervalo de backup
    - `BackupScope.database`: faz backup de **toda a instância do banco de dados**, incluindo todos os espaços e tabelas globais
    - `BackupScope.currentSpace`: faz backup apenas do **espaço ativo atual**, excluindo tabelas globais
    - `BackupScope.currentSpaceWithGlobal`: faz backup do **espaço atual mais suas tabelas globais relacionadas**, ideal para migração de locatário único ou usuário único
- **Restaurar (`restore`)**
  - `backupPath`: caminho físico para o pacote de backup
  - `cleanupBeforeRestore`: se deseja limpar silenciosamente os dados atuais relacionados antes da restauração; `true` é recomendado para evitar estados lógicos mistos
  - `deleteAfterRestore`: exclui automaticamente o arquivo de origem do backup após uma restauração bem-sucedida

```dart
// Example: export the full data package for the current user
final backupPath = await db.backup(
  compress: true,
  scope: BackupScope.currentSpaceWithGlobal,
);

// Example: restore from a backup package and clean up the source file automatically
final restored = await db.restore(
  backupPath,
  cleanupBeforeRestore: true,
  deleteAfterRestore: true,
);
```

### <a id="error-handling"></a>Códigos de status e tratamento de erros

Existem dois canais para feedback de erros e exceções no ToStore:

> [!NOTE]
> **Base de Diagnóstico Unificada**: Sejam retornados via modelo de resultado de resposta (`statuses` em `DbResult`/`QueryResult`) ou lançados via exceções fatais (`statuses` em `DbException`), todos os estados de diagnóstico são uniformemente baseados no sistema estruturado **`ResultStatus`** e compartilham os mesmos códigos de status, garantindo consistência.

1. Modelo de Resultado de Resposta (Result-based Response)
Para operações diárias como inserção, atualização, exclusão, consulta, transações e modificações de esquema de tabela em tempo de execução. Essas operações não lançarão exceções ao encontrar violações de restrição, falhas de validação ou argumentos inválidos. Em vez disso, o ToStore envolve os resultados usando `DbResult` ou `QueryResult`, registrando todas as informações de diagnóstico na lista de status. Isso garante que erros lógicos de negócios comuns não interrompam o banco de dados.

- **`hasErrors`: Indica se há erros na operação atual. Em operações em lote ou transações, se houver pelo menos um erro, esta propriedade é `true`.**
- **`statuses`: Uma lista detalhada de todos os diagnósticos `ResultStatus` da operação. Suporta uma correspondência de ordem 1:1, muito útil para operações em lote.**
- **`firstPrimaryKey`: Lê a chave primária gerada fisicamente de forma direta durante uma única operação de inserção/escrita sem a necessidade de analisar `statuses` manualmente.**
- **`ResultType`: Enumeração para a categoria de status, conveniente para o tratamento de ramificações e verificações (por exemplo, `isBusinessError`, `isDeveloperError`).**

2. Lançamento de Exceções (Exception-based Throwing)
Para erros fatais causados por descuido do desenvolvedor ou falhas de design (por exemplo, falha na verificação do esquema durante `ToStore.open`, incompatibilidade da versão do motor, corrupção fatal na migração de dados, etc.). Nesses casos, o ToStore lança `DbException` para interromper a execução, solicitando que o desenvolvedor retifique.

> [!WARNING]
> Diretrizes de Desenvolvimento: Erros comerciais comuns não devem lançar exceções; eles devem ser retornados no modelo de resultado de resposta para evitar a interrupção do tempo de execução do aplicativo.

---

### Exemplos de erros e exceções

#### 1. Tratamento de resposta para uma única gravação

```dart
final result = await db.insert('users', {
  'username': 'john',
  'email': 'john@example.com',
});

if (result.hasErrors) {
  // Obter o primeiro tipo de erro e descrição
  print('Operation failed: [\${result.firstType.codeKey}] \${result.message}');
} else {
  print('Gravação bem-sucedida, a chave primária é: \${result.firstPrimaryKey}');
}
```

#### 2. Diagnóstico detalhado na gravação em lote

```dart
final batchResult = await db.batchInsert('users', [
  {'username': 'alice', 'email': 'alice@example.com'},
  {'username': 'bob', 'email': 'invalid-email-format'}, // Validation fails
]);

if (batchResult.hasErrors) {
  print('A operação em lote falhou parcialmente: bem-sucedida \${batchResult.successCount}, falhou \${batchResult.failedCount}');
  
  for (final status in batchResult.statuses) {
    final int idx = status.index;
    
    if (status is ConstraintStatus) {
      print('Index [\$idx] Violação de restrição! Tabela! Tabela: \${status.tableName}, campos: \${status.fields}');
    } else if (status is InvalidArgumentStatus) {
      print('Index [\$idx] Erro de argumento! Parâmetro! Parameter: \${status.parameterName}, valor passado: \${status.passedValue}');
    } else if (status.type != ResultType.success) {
      print('Index [\$idx] Ocorreu um erro: [\${status.codeKey}] \${status.message}');
    }
  }
}
```

#### 3. Erro fatal e captura de exceção de inicialização (DbException)

```dart
try {
  // Initialize database with schemas that might have validation issues
  final db = await ToStore.open(schemas: appSchemas);
} on DbException catch (e) {
  print('❌ Exceção fatal de banco de dados! Mensagem de erro: \n\${e.message}');
  
  // Iterate through the detailed status list in the exception
  for (final status in e.statuses) {
    if (status is SchemaValidationStatus) {
      print('Falha na validação do esquema! Tabela! Tabela: \${status.tableName}, campo: \${status.field}, configuração inválida: \${status.wrongValue}');
    } else {
      print('Informações de diagnóstico: [\${status.codeKey}] \${status.message}');
    }
  }
}
```

Para obter a lista completa de tipos de erro, códigos de status folha, formatos de serialização JSON e mapeamentos de campos, consulte a especificação completa: [Especificação de diagnóstico automático e resolução de status do ToStore ResultStatus](result_status_specification.md).

### <a id="logging-diagnostics"></a>Log de retorno de chamada e diagnóstico de banco de dados
O ToStore pode rotear logs do ciclo de vida do banco de dados de volta para a camada de negócios por meio de `ToStore.setLogConfig(...)`.

- O retorno de chamada `onLog` recebe todos os registros de log `LogRecord` que passam pelos filtros atuais `enableLog` e `logLevel`.
  - **LogLevel.error**: Ocorreu um erro local, não afeta o funcionamento normal.
  - **LogLevel.critical**: Erro global de nível de desastre (como disco cheio, memória insuficiente, falha grave de migração, etc.) que requer intervenção manual. É recomendável acionar notificações de alarme neste nível.
- Chame `ToStore.setLogConfig(...)` antes da inicialização para que os logs gerados durante a inicialização e a migração automática também sejam capturados.

```dart
  // Configurar parâmetros de log ou retorno de chamada
  ToStore.setLogConfig(
    enableLog: true,
    logLevel: debugMode ? LogLevel.debug : LogLevel.warn,
    logLabel: 'my_app_db', // Título cinza claro no topo do log para distinguir aplicativos ou instâncias de banco de dados,
    onLog: (log) {
      // Em produção, warn/error/critical podem ser reportados ao backend ou plataforma de log
      // log.level corresponde ao nível de log (LogLevel.debug, info, warn, error, critical)
      // log.message corresponde ao texto do log processado
      // log.status corresponde ao estado de diagnóstico ResultStatus subjacente (contém code e codeKey)
      if (!debugMode && (log.level == LogLevel.warn || log.level == LogLevel.error || log.level == LogLevel.critical)) {
        developer.log(log.message, name: 'my_app_db', time: log.timestamp);
      }
    },
  );

  final db = await ToStore.open();
```
## <a id="security-config"></a>Configuração de segurança

> [!WARNING]
> **Gerenciamento de chaves**
>
> | Chave | Função | Como alterar | Reescrita completa dos dados? |
> | :--- | :--- | :--- | :--- |
> | **`encodingKey`** | Chave de criptografia de dados | Definir novo valor e `open` novamente | **Sim** (lento) |
> | **`encryptionKey`** | Chave de segurança; protege `encodingKey` | Chamar `db.rotateEncryptionKey` em tempo de execução | **Não** (rápido) |
>
> Nunca codifique chaves sensíveis. Para vincular ao dispositivo, armazene `encryptionKey` no Keychain / Keystore / enclave seguro do SO e passe-o ao motor.

```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    encryptionConfig: EncryptionConfig(
      // Supported: none, xorObfuscation, chacha20Poly1305, aes256Gcm
      encryptionType: EncryptionType.chacha20Poly1305,

      // Data encryption key: encrypts table/index/log data; changing it triggers a background rewrite
      encodingKey: 'Your-Encoding-Key...',

      // Security key: protects encodingKey; rotate online via db.rotateEncryptionKey
      encryptionKey: 'Your-Secure-Encryption-Key...',

      // standard: critical table data, B-tree indexes, and log payloads
      // full: encrypts the entire engine files
      encryptionScope: EncryptionScope.standard,
    ),
    // Enable crash recovery logging (Write-Ahead Logging), enabled by default
    enableJournal: true,
    // Whether transactions force data to disk on commit; set false to reduce sync overhead
    persistRecoveryOnCommit: true,
  ),
);
```

**Alterar `encodingKey`**: defina o novo valor em `EncryptionConfig` e execute `open` novamente. O mecanismo detecta a alteração e migra os dados automaticamente em segundo plano, sem intervenção da aplicação.

**Rotacionar `encryptionKey`** (rotação periódica de segurança/conformidade): sem reescrita de dados; executável online.

```dart
// If encryptionKey was never set explicitly, oldKey can be omitted
final result = await db.rotateEncryptionKey(newKey: 'new-secure-key');
// Or: await db.rotateEncryptionKey(oldKey: 'old-key', newKey: 'new-key');
if (result.hasErrors) {
  // Tratar falha (oldKey incorreto, migração de encodingKey em andamento, etc.)
  return;
}
// Sucesso: config em memória atualizada; passe o encryptionKey mais recente no próximo ToStore.open
```

### Criptografia em nível de valor (ToCrypto)

A criptografia completa do banco de dados protege todos os dados de tabelas e índices, mas pode afetar o desempenho geral. Se você precisar proteger apenas alguns valores confidenciais, use **ToCrypto**. Ele é desacoplado do banco de dados, não requer instância `db` e permite que seu aplicativo codifique/decodifique valores antes da gravação ou após a leitura. A saída é Base64, que cabe naturalmente em colunas JSON ou TEXT.

- **`key`** (obrigatório): `String` ou `Uint8List`. Se não tiver 32 bytes, SHA-256 será usado para derivar uma chave de 32 bytes.
- **`type`** (opcional): tipo de criptografia de `ToCryptoType`, como `ToCryptoType.chacha20Poly1305` ou `ToCryptoType.aes256Gcm`. O padrão é `ToCryptoType.chacha20Poly1305`.
- **`aad`** (opcional): dados adicionais autenticados do tipo `Uint8List`. Se fornecidos durante a codificação, os mesmos bytes também deverão ser fornecidos durante a decodificação.

```dart
const key = 'my-secret-key';
// Encode: plaintext -> Base64 ciphertext (can be stored in DB or JSON)
final cipher = ToCrypto.encode('sensitive data', key: key);
// Decode when reading
final plain = ToCrypto.decode(cipher, key: key);

// Optional: bind contextual data with aad (must match during decode)
final aad = Uint8List.fromList(utf8.encode('users:id_number'));
final cipher2 = ToCrypto.encode('secret', key: key, aad: aad);
final plain2 = ToCrypto.decode(cipher2, key: key, aad: aad);
```


## <a id="advanced-config"></a>Explicação da configuração avançada (DataStoreConfig)

> [!TIP]
> **Inteligência de configuração zero**
> O ToStore detecta automaticamente a plataforma, as características de desempenho, a memória disponível e o comportamento de E/S para otimizar parâmetros como simultaneidade, tamanho do fragmento e orçamento de cache. **Em 99% dos cenários de negócios comuns, você não precisa ajustar `DataStoreConfig` manualmente.** Os padrões já oferecem excelente desempenho para a plataforma atual.


| Parâmetro | Padrão | Objetivo e recomendação |
| :--- | :--- | :--- |
| **`yieldDurationMs`** | **8ms** | **Recomendação principal.** O intervalo de tempo usado quando tarefas longas resultam. `8ms` se alinha bem com a renderização de 120fps/60fps e ajuda a manter a interface do usuário suave durante grandes consultas ou migrações. |
| **`maxQueryOffset`** | **10.000** | **Proteção de consulta.** Quando `offset` excede esse limite, um erro é gerado. Isso evita E/S patológica de paginação de deslocamento profundo. |
| **`defaultQueryLimit`** | **1000** | **Proteção de recursos.** Aplicado quando uma consulta não especifica `limit`, evitando o carregamento acidental de conjuntos de resultados massivos e possíveis problemas de OOM. |
| **`cacheMemoryBudgetMB`** | (automático) | **Gerenciamento de memória refinado.** Orçamento total de memória cache. O mecanismo o utiliza para conduzir a recuperação de LRU automaticamente. |
| **`enableJournal`** | **verdade** | **Autocorreção de falhas.** Quando ativado, o mecanismo pode se recuperar automaticamente após falhas ou falhas de energia. |
| **`defaultRecoveryDurability`** | **`standard`** | **Garantia de recuperação na resposta.** Define o nível de recuperação autorrecuperável antes que as operações de gravação retornem o resultado:<br>• **`standard` (Padrão)**: **À prova de falhas antes da resposta.** Protegido contra travamentos, exceções e encerramentos OOM.<br>• **`durable`**: **À prova de corte de energia antes da resposta.** Persistência física forçada antes do retorno; recuperação completa mesmo com queda de energia repentina.<br>• **`async`**: **Rendimento máximo.** Retorna imediatamente e salva em segundo plano; para poucos dados, janela de perda de apenas alguns milissegundos após responder. |
| **`defaultVectorReadConsistency`** | **`auto`** | **Consistência padrão da busca vetorial** quando `consistency` é omitido em `vectorSearch` / `matchVector`:<br>• **`auto` (padrão)**: Equilibra latência e visibilidade — imediata após escritas pouco frequentes/pequenas; durante escritas sustentadas de alta frequência ou lotes grandes, prioriza o throughput de busca até a sincronização em segundo plano.<br>• **`strong`**: Sempre inclui as escritas mais recentes (pode adicionar latência sob carga intensa de escrita).<br>• **`eventual`**: Busca apenas dados de índice sincronizados para o máximo throughput estável. |
| **`persistRecoveryOnCommit`** | **verdade** | **Forte garantia de durabilidade.** Quando verdadeira, as transações confirmadas são sincronizadas com o armazenamento físico. Quando falso, a liberação é feita de forma assíncrona em segundo plano para melhor velocidade, com um pequeno risco de perda de uma pequena quantidade de dados em falhas extremas. |
| **`ttlCleanupIntervalMs`** | **300.000** | **Pesquisa TTL global.** O intervalo em segundo plano para verificação de dados expirados quando o mecanismo não está ocioso. Valores mais baixos excluem os dados expirados mais cedo, mas custam mais despesas gerais. |
| **`kvCapacityConfig`** | **null** | **Capacidade KV do espaço.** Limite FIFO/LRU para chaves do espaço; não defina `sourceField`. Veja [Evicção por capacidade](#capacity-eviction). |
| **`globalKvCapacityConfig`** | **null** | **Capacidade KV global.** Mesma forma que `kvCapacityConfig`. |
| **`maxConcurrency`** | (automático) | **Controle de simultaneidade computacional.** Define a contagem máxima de trabalhadores paralelos para tarefas intensivas, como computação vetorial e criptografia/descriptografia. Mantê-lo automático geralmente é melhor. |

```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    yieldDurationMs: 8, // Excellent for frontend UI smoothness; for servers, 50ms is often better
    defaultQueryLimit: 50, // Force a maximum result-set size
    enableJournal: true, // Ensure crash self-healing
    defaultRecoveryDurability: RecoveryDurability.standard, // À prova de falhas antes da resposta
  ),
);
```

### <a id="platform-runtime"></a>Suporte a plataformas e runtime

A implementação em Dart do ToStore é escrita em Dart puro, sem dependências binárias nativas ou configuração de canais de plataforma — zero configuração em Android, iOS, macOS, Windows, Linux, HarmonyOS, servidores Dart e Web (compatível com JavaScript e WebAssembly / Wasm, com persistência no navegador via IndexedDB).

### <a id="bundle-size"></a>Otimização de tamanho (módulos sob demanda)

Por padrão, `ToStore.open()` e `ToStore.memory()` usam `ToStoreModules.all`, habilitando tabelas estruturadas, KV, busca vetorial, busca de texto completo e recuperação esparsa neural prontas para uso. Juntos, os índices vetoriais, de texto e esparsos adicionam apenas cerca de **1 ~ 1,3 MB** (referência por ABI), portanto a maioria dos aplicativos pode usar a configuração padrão diretamente.

Se o aplicativo tiver restrições rigorosas de tamanho e não precisar de determinados recursos de busca, passe um preset mais enxuto de `ToStoreModules` em **todos** os pontos de chamada de `ToStore.open()` / `ToStore.memory()` do projeto. Em builds Release em todas as plataformas (Android, iOS, macOS, Windows, Linux, HarmonyOS, Web), os recursos não habilitados são removidos automaticamente:

| Preset | Recursos incluídos |
| :--- | :--- |
| `ToStoreModules.all` (padrão) | Tabelas estruturadas + KV + vetorial + texto completo + esparso |
| `ToStoreModules.core` | Apenas tabelas estruturadas + KV (menor tamanho) |
| `ToStoreModules.vector` | Tabelas estruturadas + KV + busca vetorial |
| `ToStoreModules.textSparse` | Tabelas estruturadas + KV + texto completo + esparso |
| `presetA + presetB` | Combine livremente qualquer subconjunto com `+` |

```dart
// Apenas tabelas estruturadas + KV (recursos não usados são removidos no Release)
final db = await ToStore.open(
  dbPath: appDbPath,
  modules: ToStoreModules.core,
);

// Ou habilite e combine conforme necessário:
// modules: ToStoreModules.vector
// modules: ToStoreModules.textSparse
// modules: ToStoreModules.vector + ToStoreModules.textSparse
```

> **Dica**: Tentar criar, gravar ou consultar um índice vetorial, de texto ou esparso desabilitado lança imediatamente uma `DbException` clara (`ResultType.devModuleNotEnabled`).

---

## <a id="performance"></a>Desempenho e Experiência

### Referências

Destaques do suite 100K e validação edge em escala de bilhão (3 rodadas, standard durability, 2026-10-08):

| Metric | Result |
| :--- | :--- |
| Cold start | **~35 ms** (stable vs data scale) |
| PK Read (Hot Cache) | **4.5M ops/s** |
| Batch Insert | **588K ops/s** |
| Pagination (Hot Cache) | **579K ops/s** |
| ANN @ depth 1 (~91%) | **36K ops/s** |

Gráficos completos e todas as operações: **[Benchmarks](../../BENCHMARKS.md)**.

<p align="center">
  <img src="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/basic-demo.gif" alt="ToStore Basic Performance Demo" width="320" />
</p>

- **Demonstração de desempenho básico** (<a href="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/basic-demo.mp4" target="_blank" rel="noopener">basic-demo.mp4</a>): a visualização do GIF pode não mostrar tudo. Por favor, abra o vídeo para a demonstração completa. Mesmo em dispositivos móveis comuns, a inicialização, a paginação e a recuperação permanecem estáveis ​​e suaves mesmo quando o conjunto de dados excede 100 milhões de registros.

<p align="center">
  <img src="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/disaster-recovery.gif" alt="ToStore Disaster Recovery Stress Test" width="320" />
</p>

- **Teste de estresse de recuperação de desastres** (<a href="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/disaster-recovery.mp4" target="_blank" rel="noopener">disaster-recovery.mp4</a>): durante gravações de alta frequência, o processo é interrompido intencionalmente repetidas vezes para simular travamentos e falhas de energia. ToStore é capaz de se recuperar rapidamente.


### Dicas de experiência

- 📱 **Exemplo de projeto**: o diretório `example` inclui um aplicativo Flutter completo
- 🚀 **Builds de produção**: empacotar e testar em modo release; o desempenho da versão está muito além do modo de depuração
- ✅ **Testes padrão**: os principais recursos são cobertos por testes padronizados


Se o ToStore ajudar você, dê-nos um ⭐️, é uma das melhores formas de apoiar o projeto. Muito obrigado!

## <a id="contribute"></a>🤝 Contribuir

O ToStore é um mecanismo de dados moderno em evolução contínua, e acolhemos calorosamente as contribuições da comunidade.
Seja corrigindo bugs, melhorando a documentação, refinando a arquitetura ou propondo novas ideias, você pode participar via PR:

- 🔗 **Enviar PR**: [Pull Requests](https://github.com/TowayWorld/tostore/pulls)
- 📖 **Repositório**: [GitHub](https://github.com/TowayWorld/tostore)
- 📢 **Relatório de problemas**: [GitHub Issues](https://github.com/TowayWorld/tostore/issues)
- 💬 **Discussão técnica**: [GitHub Discussions](https://github.com/TowayWorld/tostore/discussions)

> Interessado em nosso trabalho e projetos de código aberto? Damos as boas-vindas à cocriação e colaboração — visite [Toway no GitHub](https://github.com/TowayWorld) para entrar em contato.
