# `atum.app-catalog/2` look amendment

`AppDescriptorV2` gains this optional, presentation-only field:

```ts
look: LookPackPublished | null
```

It is omitted unless the request advertises `X-Atum-Look-Pack: 1`. The look
has its own `version` and `digest`; neither the field nor its bytes participate
in the registration/app-version digest. The standalone Look Pack branch does
not project `look.chat.tokens` into the existing `presentation` object. That
presentation projection is deferred to the #676 catalog-v2 assembly, where it
can be added against the final `AppDescriptorV2` shape rather than through a
temporary mirror helper.

`presentation.background_pattern` and `AppThemeBackgroundPatternSchema` are
deprecated. The only proposed value, `gravity-well`, is an app-named built-in
that would require every client to redraw Moon's art. Producers set it to
`null` while the open catalog-v2 change exists; consumers ignore it. It must
be deleted from catalog v2 before that contract freezes, and no client may
implement it.

