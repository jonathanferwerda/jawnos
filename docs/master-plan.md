# The Master Plan — the 2016 whiteboard and the two-year goal

**Status:** seeded 2027-01-02 (claim 00000144, slice 00001422). The claims-board
roadmap job is **The Master Plan**, job `00001423` (labels `roadmap`), with 18
child slices listed below; every child slice names this doc as its source.

**Source:** the owner's original March 2016 master plan is a photographed
whiteboard on the laptop at `~/workspace/flashdrive 10192023/Business/Whiteboards/20160317_094500.jpg`
(Samsung SM-N920W8, EXIF 2016-03-17 09:53:10, 4191×2358). It has no typed title
or date; the owner calls it the original master plan. It was transcribed with
the house vision role; uncertain readings are marked `[?]`.

The code-resident copy of the same tree is `perl/gb/07_master_plan.pl`
(`$gb::master_plan`, `team -> clubs -> communities -> projects`). Today it is
read only by one template, the ticket-request team dropdown
(`templates/store/ticket_request_privilege.html.ep`); it is not stored, editable
or linked to any row (`docs/roadmap-handoff.md` "Platforms & multi-user").

## The two-year goal

A full JawnOS computer in two years. Every house machine — the box, the laptop,
the phone, the table — runs JawnOS itself: the compositor desktop, JawnOS's own
`jawn-web` engine, the native screens, the house services and the business units
of the master plan, at idle cost at or below today, with the WebUI kept as the
fallback. The architecture directions are in `docs/roadmap.md`: Perl stays the
server, Windows native is the active platform lane, engine path is B checkpoint
now and A long-term, and this season is installation and idle cost.

## The 2016 whiteboard, as drawn

Seven large branches radiate from the centre **The Master Plan**:

### Operations
- **Staff**: Incentive Programs, Benefits, Product, Payroll, HR, Scheduling, Training
  (Apprenticeship, Manuals, and one illegible `[?]` term).
- **Administration**: Secretary, Collections, Utilities, Invoicing (projects:
  Utilities), loose text `letterhead`, `communication`, `email`, `phones`.
- **Brand**: Name, CSR (Classes), Logo; loose `psychographics`.
- **Purchasing**: Replenish/Replacement, Suppliers.
- **Disaster**: Mentors.

### Marketing
- **Our Customers**: Community.
- **Public Image**: Trade Shows, Punctuality, Vehicles, Briefcases, Uniforms.
- **Web Presence**: Videohelp Forums, Blog.
- **Brand** and **Communication** (Letterhead, Phones, Email) overlap the left
  branch; **Research** joins across from Offerings.

### Offerings
- **Projects**, **Businesses**, **Homes**, **Quality**, `<redacted> Service`,
  **Pricing** (Sales, Formulas, `<redacted>/Asset`), **Research**.
- **IT Services**: Appointments (Punchclock, Maps), Farms, Bare Metal/Dedi,
  Databases, Programming Services.
- **Server Software**: Farms, Bare Metal Dedi, Databases, Programming Services.
- **Embedded**: SBC, Wireless, Circuits, Sensors, Interfaces, Microcontrollers.

### Financial / Legal
- **Contracts**, **Cash Flow**, **Terms of Use**, **Accounting** (Book Keeping,
  Tax), **Wages** (Contracts, Employees), **Insurance** (Warranties),
  **International trade**, **Pricing** (Sales, Formulas), `<redacted>/Asset`.

### Organization
- **Location**: Warehouse (Waste Disposal/bins; projects Inventory Controls,
  Stock Moves, Transportation), Offices (Barns, Giant Whiteboards, Furniture,
  Rent v. Buy, Number, Art, Decor, Work From Home, Floor Plan), Home Base.
- **Corporate Culture**: Recognition, Express Love, Meals.
- **Chain of Command**: Job Delegation, Departments, My Roles (Travelling,
  Retirement, Boundaries, Fulfillment, Personal Goals, Management Style,
  Speeches, Successor, Timeline, Vacations, Hours, `<redacted>`).
- **Positions**: Growth Transitions, Graduating.

### Systems
- **Code of Conduct**: Conflict Resolution.
- **I.T.**: Computers, Network.
- **Time Management**.
- **Ethical/Legal**.
- **Software**: Design, Capabilities, Security.

### Planning
- **Business Plan**: Scope, Timeline.
- **Mission**: Competitive Advantages, Value.
- **Goals and Milestones**: Measurement, Revenue, Forecasts (employees,
  customers), Growth.
- **Budgeting**, **Disaster**, **Mentors**, **Fund Acquisition** (Benefits,
  Savings, Loans: Cost of Plan).

## How the current tree maps (landed / partial / open)

| Master-plan branch | What JawnOS has today | Status |
|---|---|---|
| Organization — Chain of Command / Positions | `docs/roadmap-handoff.md` multi-user construct tree (P0–P4); `lib/JawnOS/Domain/Roles.pm` (six presets follow the master plan's departments); `Domain/People.pm`, `people` app; `$gb::chairs` | partial — roles and people exist; `construct_links`/`construct_members` and `can()` are open (P1–P3) |
| Location — Warehouse / Offices | `inventory` app, `Domain/Warehouse.pm`, `UiInventory`/`UiWarehouse`; market/scan/packages; `docs/workspaces-house.md`; `docs/design-roadmap.md` (giant whiteboards, furniture, floor plan) | partial — warehouse and inventory apps exist; stock moves, transport, waste disposal and office floor plan are open |
| Corporate Culture | Health/appreciations/recognition pieces; `Domain/Health*` | open/partial |
| Systems — Software (Design, Capabilities, Security) | `docs/design-roadmap.md` slices 1–17 built; `docs/bench-roadmap.md`; `docs/jkeyboard-roadmap.md`; `docs/crypto-profile.md`; `docs/house-key-*`; jawncode/coding agents | active |
| Systems — I.T. (Computers, Network) | `Domain/Network.pm`, `Network2.pm`, `Device.pm`, `Power.pm`, `Security.pm`; `network` app; `docs/infrastructure-roadmap.md`; `docs/platform-roadmap.md` | active |
| Systems — Time Management | `Domain/Schedule.pm`, `tasks` app, `budget`/calendar pieces | partial |
| Systems — Code of Conduct / Ethical/Legal | — | open |
| Planning — Business Plan / Mission / Goals & Milestones | `docs/roadmap.md` (direction and season steps); `Domain/Budget.pm`, `Budget2.pm`; `budget` app | partial — budget exists; goals, milestones, measurement, forecasts, growth are open |
| Operations — Staff (Product, Incentives, Benefits, Payroll, HR, Scheduling) | `Domain/Schedule.pm`, `Domain/Shifts.pm` (store drawer shifts), `Domain/Pay.pm`/`Pay2.pm`, `Domain/People.pm`, `Domain/Roles.pm` | partial — scheduling and till shifts exist; HR, benefits, incentives, payroll are open |
| Operations — Training (Manuals, Apprenticeship) | help topics (`docs/help-workflow.md`), `Chapter.pm` for media chapters | open for training/manuals |
| Operations — Administration (Collections, Secretary, Payroll, Invoicing) | `Domain/Accounting.pm` (double-entry journal), `Domain/Tax.pm`, `app_transaction`, `transaction` app, `Domain/Budget.pm` | partial — accounting/tax/invoicing pieces exist; collections, secretary, payroll, utilities are open |
| Operations — Purchasing (Replenish, Suppliers) | `inventory` app, `packages` app, `Domain/Transaction.pm`, market/scan receipt flow | partial — replenish/supplier ordering is open |
| Marketing — Our Customers, Brand, Communication, Web Presence, Public Image | `docs/marketing.md`; `scripts/app_publish.pl`; `Domain/Article.pm` (magazine/homepage); `email`, `chat`, `notifications`; `phone` | partial — publishing/email/chat exist; blog/forums/public image are open |
| Offerings — Projects, Businesses, Homes, Quality, Service, Pricing, Sales, Research | `project` app, `tasks`, `Domain/Project.pm`; `appointment`/`appointment2`; `Domain/Tax.pm` pricing formulas; `Domain/Design/Parts.pm` | partial |
| Offerings — IT Services / Server Software / Embedded | `jawnql` done (`docs/jawnql.md`); `docs/infrastructure-roadmap.md`; firmware `jp/ jt/ jw/`, `Domain/Embedded.pm`/`Embedded2.pm`, `Domain/Boardpins.pm`, `docs/AGENTS-firmware.md`, `docs/j-kernel.md` | active/partial |
| Financial/Legal — Accounting, Tax, Wages, Contracts, Insurance, Terms of Use, Cash Flow, International trade | `Domain/Accounting.pm`, `Domain/Tax.pm`, `Domain/Pay.pm`; budgets | partial — contracts, insurance, terms of use, cash flow, international trade are open |

## The two-year plan

The plan is run as slices on the claims board under **The Master Plan** job
`00001423`. Existing roadmaps stay the single home for their subjects
(`docs/roadmap.md` "Where the roadmaps meet"); the master-plan slices either
fill a master-plan domain gap no roadmap owns, or carry the multi-user construct
tree that turns `$gb::master_plan` into stored data.

### Slices on the board (parent 00001423)

| Order | Job | Slice | Estimate |
|---|---|---|---|
| 1 | `00001426` | Master Plan P1 — App identity, membership and the construct tree | 4w |
| 2 | `00001429` | Master Plan P2 — Admission, tickets and construct context | 3w |
| 3 | `00001430` | Master Plan P3 — Scoped shared data and per-construct keys | 5w |
| 4 | `00001431` | Master Plan P4 — Per-team containers and cross-club federation | 8w |
| 5 | `00001432` | Master Plan — Organization: positions, departments and chain of command | 3w |
| 6 | `00001433` | Master Plan — Organization/Location: offices, home base and floor plan | 2w |
| 7 | `00001434` | Master Plan — Location/Warehouse: stock moves, transport and waste disposal | 2w |
| 8 | `00001435` | Master Plan — Planning: goals, milestones, measurement and forecasts | 3w |
| 9 | `00001436` | Master Plan — Operations: staff, scheduling, HR, benefits, incentives and payroll | 4w |
| 10 | `00001437` | Master Plan — Operations: training, manuals and apprenticeship | 2w |
| 11 | `00001438` | Master Plan — Operations/Administration: invoicing, collections, utilities and secretary | 3w |
| 12 | `00001439` | Master Plan — Operations/Purchasing: suppliers, replenish and purchase orders | 2w |
| 13 | `00001440` | Master Plan — Marketing: brand, web presence and public image | 2w |
| 14 | `00001441` | Master Plan — Offerings: projects, businesses, homes, pricing, sales and research | 3w |
| 15 | `00001442` | Master Plan — Offerings: IT services, server software and embedded | 3w |
| 16 | `00001443` | Master Plan — Financial/Legal: accounting, tax, wages, contracts, insurance, terms and cash flow | 4w |
| 17 | `00001444` | Master Plan — Systems: code of conduct, time management and ethical/legal | 2w |
| 18 | `00001445` | Master Plan — Corporate Culture: recognition, express love and meals | 1w |

P1 depends on P0 (`00000154`); P2–P4 chain from P1; the domain slices all depend
on P1 and can run in parallel once the construct tree exists.

### Horizon 1 — the computer (now to ~6 months)
- **Engine path**: B checkpoint then A `jawn-web` (roadmap job 00000005).
- **Windows native** (00000003), **desktop compositor session** (00000004).
- **Multi-user construct tree** P1–P4 (roadmap job 00000006; P0 open as 00000154).
- **Office** completion (00000009), **Stage** (00000013), **Studio audio** (00000012).
- **Design / bench / jkeyboard / j-kernel / infrastructure** (their roadmap jobs).
- **Phone/Android parity** and the remaining handoff slices (00000006).

### Horizon 2 — the house's business units
Turn each master-plan branch into working JawnOS surfaces, using the
construct tree (clubs/communities/projects = business units, teams, projects):

1. Persist the construct tree from `$gb::master_plan` (P1).
2. Organization: positions, departments, chain of command, roles and
   `can()` on the construct rows (P2–P3).
3. Location: warehouse stock moves, transport, waste disposal, offices and
   home base (spaces/floor plan).
4. Operations: staff (HR, payroll, benefits, incentives, scheduling),
   training/manuals, administration (collections, secretary, utilities),
   purchasing (replenish, suppliers).
5. Planning: goals and milestones, measurement, forecasts, growth, budgeting
   and fund acquisition.
6. Marketing: brand, web presence (blog/forums), public image, communication.
7. Offerings: projects, businesses, homes, quality, service, pricing, sales,
   research; IT services, server software, embedded.
8. Financial/Legal: accounting, tax, wages/contracts, insurance, terms of use,
   cash flow, international trade.
9. Systems: code of conduct/conflict resolution, time management, ethical/legal.

Each slice is posted as a child job with paths, acceptance and estimate; landed
pieces are noted in the slice body rather than re-posted as open work.

## Risks and open questions
- The whiteboard's business plan is a 2016 operating plan; some terms are
  illegible or redacted (`[?]`). Reconcile with the owner before building
  a domain whose wording is uncertain.
- The master-plan branches overlap the existing roadmaps; keep the
  `docs/roadmap.md` single-home table authoritative and link rather than fork.
- Tenancy decisions in `docs/roadmap-handoff.md` "Decisions needed before code"
  still need the owner's confirmation before P1 writes rows.
