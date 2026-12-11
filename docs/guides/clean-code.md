# Clean code in a Spider app

How the code of a Spider app is written, so that any file reads the same and
the next change has an obvious place. These are conventions, not limits of the
framework: the ones `spider check` verifies are named, the others are for
people and coding agents.

They are mandatory for every change, by people and coding agents alike.
Use what Spider already gives (a module, an extractor, a component, a
check, a CLI command) before writing your own. A change is done when `zig
build test` and `spider check` pass; a rule that seems wrong for the case
is asked about, never skipped.

## Where things go

| What | Where |
|---|---|
| Start of the app | `src/main.zig` |
| Routes and who may call them | `src/features/<feature>/routes.zig` |
| What each request does | `controller.zig` |
| Types and the rules about them | `model.zig` |
| SQL | `repository.zig` |
| A process of several steps | a file named for it: `place_order.zig` |
| Values prepared only for a screen | `present.zig` |
| Screens and components of the feature | `views/` |
| What several features use | `src/core/` (Zig), `src/shared/` (templates) |

A feature has only the files it needs. There is no `utils`, `helpers` or
`service` file: a name that says nothing collects everything.

A feature that grows is split by resource, each with its own files:
`finance/revenues/routes.zig`, re-exported by the feature's `routes.zig` as
`pub const revenues = @import("revenues/routes.zig").build;`.

## Every file

- One subject per file. What matters first, then what it calls, in the order
  it is called.
- Whole names from the domain: `Product` is one, `products` are many. No
  abbreviations, no `data`, `info`, `manager`.
- A function does one thing and fits on a screen: 20 lines for a handler, 70
  for anything else.
- Return early; the good path is not indented.
- A comment says why, or what a reader cannot see. What the code does is said
  by its names. Nothing commented out, except the `defaults()` line of a
  generated `routes.zig`, which `spider g auth` uses.
- Nothing unused: no function, field, class, route or file "for later".
- Repeated twice is fine; the third time, it becomes a function.
- Errors are returned, not swallowed: `catch {}` needs its reason beside it.

## `main.zig`

The whole app in one place, read from top to bottom: the database, then the
server with its middlewares, its features and its error handler.

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    try db.init(allocator, init.io, .{});
    defer db.deinit();

    try core.db.migrations.migrate(allocator);

    var app = spider.app(.{});
    defer app.deinit();

    try app
        .use(spider.logger)
        .mount(features)
        .onError(spider.errorHandler(.{ .template_not_found_is_404 = true }))
        .listen(.{});
}
```

`mount(features)` takes every feature of `src/features/mod.zig`: there is no
list of routes here, and no logic: it only puts things together. `migrate`
applies nothing under `spider routes` and `spider check --modules`, which only
report.

## Controllers

A handler tells what happens, one step per line. Whoever does each step lives
in the file of its subject: validation in the model, SQL in the repository.

```zig
pub fn update(c: *Ctx, id: Id, form: Form) !Response {
    const input = form.value.trimmed();

    const errors = model.validate(input);
    if (errors.any()) return invalid(c, .{ .id = id.value, .name = input.name, .errors = errors });

    const product = try repository.update(c.arena, id.value, input) orelse return error.NotFound;
    return saved(c, product);
}
```

- What the handlers repeat is named once, at the top:
  `const Id = spider.Path(i64, "id");`, `const Form = spider.Form(model.Input);`.
- Answers several handlers give (`saved`, `invalid`) are private functions at
  the end of the file.
- A missing record is `error.NotFound`, never a page with empty fields.
- Who may call a route is in `routes.zig`, not in the handler.

## Models

Types and the rules about them, with no database and no HTTP: that is what
makes them easy to test.

```zig
pub fn validate(input: Input) Errors {
    var errors: Errors = .{};

    if (input.name.len == 0) {
        errors.name = "Give the product a name.";
    } else if (input.name.len > max_name) {
        errors.name = std.fmt.comptimePrint("Use at most {d} characters.", .{max_name});
    }

    return errors;
}
```

A form that is refused answers 422 with the same form, what was typed and a
message per field.

## Repositories

One function per query, the SQL on top, no decision inside.

```zig
pub fn find(arena: Allocator, id: i64) !?Product {
    const sql = "SELECT id, name FROM products WHERE id = ?1";

    return db.queryOne(Product, arena, sql, .{id});
}
```

## Templates

- **What repeats is a component.** A button, a field with its label and its
  error, a dialog: `<Button label="Save" hx-post="/books" />`. An element with
  a style of its own, used once, is a class.
- A component takes its variants as a list of values, and the attributes of
  the place it is used in with `...attrs`: a wrong variant or a misspelled name
  does not compile. A prop per attribute is not needed.
- `spider ui list` shows the components Spider has; `spider ui add button field
  modal` copies them into `src/shared/components/`, where they are the app's to
  edit, and `spider ui catalog` shows every one at `/components`.
- Components are PascalCase files. Those of one feature live in its `views/`;
  those any feature may use, in `src/shared/`. A shared component knows
  nothing of the domain: `ProductCard` is a feature's, `EmptyState` is shared.
- Every component starts with `-- props:` (`spider check`:
  `component-no-props`). More than eight props is usually two components.
- A template has at most 60 lines.
- Four spaces for each level of elements and of `if` / `for` blocks:
  `spider fmt` writes them (`spider fmt --check` in CI). An HTML
  formatter reads `if (...) {` as text and undoes the indentation inside it.
- Attributes in one order: what the element is (`class`, `type`, `name`,
  `aria-label`), its data, htmx, Alpine.
- One form for creating and editing.
- JavaScript of one expression stays in the HTML; more goes to `public/js`.
- **Live data is pushed, never polled.** What changes while a page is open
  (a dashboard, a list, a counter, a status) comes from the server over SSE,
  once, when it changes: an `sseWith` route, `hub.emitHtmlTo(channel, "",
  html)` where the data changes, and the page listening (`hx-sse:connect`
  with htmx 4, `sse-connect` + `sse-swap` with htmx 2, or `EventSource`). No
  `hx-trigger="every ..."`, no `setInterval` that fetches, no reload on a
  timer (`spider check`: `polling`). Data from elsewhere (another machine, a
  sensor, an API) is read by the server, in a job (`spider.every`) or from
  the source's own stream, and pushed to the pages.
- `ui-*` classes and Tailwind utilities; no class of the UI kit, no `style=`,
  no pasted `<svg>` (`spider check`).
- Colors by their names in the theme (`bg-base-200`, `text-primary`), never a
  fixed color: light and dark follow by themselves. Each is written once, in
  `src/theme.css`, with its light and its dark value; `spider check` reads the
  contrast.
- Every width works, from a phone (320 px) to a large screen (2560 px and
  4K), with no sideways scroll of the page: a wide table scrolls inside its
  own block (`overflow-x-auto`). Lists, tables and dashboards extend `app`,
  which takes the width of the screen: beside a side menu, all the rest of
  it, with padding at the sides and no narrow column in the middle. Text
  pages and forms extend `reading`, which keeps lines readable. A paragraph
  in `app` gets `max-w-prose`. Grids gain columns as the screen grows: one
  on a phone, then `md:`, `lg:`, `fhd:` (a Full HD window) and `big:` (QHD
  and up).
- The app moves between its pages without reloading them:
  `hx-boost:inherited="true"` on the `<body>` of its layouts (htmx 4 passes
  an attribute down to the elements inside only with `:inherited`; with
  htmx 2 it is `hx-boost="true"`). A link or a form of the app loads the
  next page with htmx and swaps it in; what `<head>` loaded (styles,
  scripts) stays, and the browser's address and history follow. With a
  side menu, only the content is swapped, so the menu stays still:
  `hx-boost:inherited="swap:outerSync select:#main target:#main"` and
  `<main id="main">`; the menu, with a fixed id, gets `hx-preserve="true"`,
  since back and forward restore the whole body. The
  handler answers the whole page as always (`c.view`), so the same page
  opened directly, or reloaded, is the same. What has to leave the page
  says `hx-boost="false"`: a download, a form that sends a file, signing
  in and out through an identity provider. A handler that answers a
  boosted request differently asks `c.isBoosted()`. An app that wants
  every page loaded whole leaves `hx-boost` out of its layouts, and says
  so in its `AGENTS.md`.
- Use what the browser has: `<dialog>` for a modal, `<label>` around its
  input, `<details>` for what opens.
- Nothing fake: no link to a page that does not exist, no made-up name or
  number.

```html
-- props: label!, variant: primary|ghost|error = "primary", icon = "", ...attrs
<button class="ui-btn ui-btn-{ variant }" { attrs }>
    if (icon != "") {
        <span class="{ icon } size-5" aria-hidden="true"></span>
    }
    { label }
</button>
```

```html
-- props: label!, error = "", hint = ""
<label class="ui-field">
    <span class="ui-label">{ label }</span>
    { slot }
    if (hint != "") {
        <span class="text-sm text-base-content/70">{ hint }</span>
    }
    if (error != "") {
        <span class="text-sm text-error" role="alert">{ error }</span>
    }
</label>
```

## Tests

- Next to what they test: a rule's in `model.zig`, the access table in
  `routes_test.zig`, whole requests in `src/app_test.zig`, which runs `main()`
  itself (`spider.testing.start`) on a database of its own.
- The name says what is true: `test "a name with only spaces is refused"`.
- A file that only puts others together has none.
- A fix starts with the test that fails.

## Another architecture

`mount` takes any `spider.Group`, and `c.view` finds a template in any folder
(a `views/`, a `templates/` or a `layouts/` folder, or a PascalCase file
anywhere). The layout by features is what `spider g` writes and `spider check`
expects.
