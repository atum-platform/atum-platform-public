-- First conversation-provider conformance policy. The policy is deliberately
-- disabled: applying this migration does not enable provider traffic or create
-- any room. Activation is an operational step after anonymous transport passes.

insert into atum.anonymous_presentation_profiles (
  id, default_locale, aliases, avatar_keys, source_labels
) values (
  'moon.nhan-duyen.v1',
  'vi',
  '[
    {"key":"moc-lan","labels":{"vi":"Mộc Lan","en":"Magnolia"}},
    {"key":"truc-xanh","labels":{"vi":"Trúc Xanh","en":"Bamboo"}},
    {"key":"hai-duong","labels":{"vi":"Hải Đường","en":"Camellia"}},
    {"key":"nguyet-que","labels":{"vi":"Nguyệt Quế","en":"Laurel"}},
    {"key":"thach-thao","labels":{"vi":"Thạch Thảo","en":"Aster"}},
    {"key":"tuong-vi","labels":{"vi":"Tường Vi","en":"Rose Myrtle"}},
    {"key":"phong-lan","labels":{"vi":"Phong Lan","en":"Orchid"}},
    {"key":"hoa-dang","labels":{"vi":"Hoa Đăng","en":"Lantern"}}
  ]'::jsonb,
  array[
    'moon-lotus', 'moon-bamboo', 'moon-camellia', 'moon-laurel',
    'moon-aster', 'moon-myrtle', 'moon-orchid', 'moon-lantern'
  ],
  '{"vi":"Moon Nhân Duyên · Ẩn danh","en":"Moon Match · Anonymous"}'::jsonb
);

insert into atum.conversation_provider_policies (
  app_id, policy_id, presentation_profile_id, status, rate_limit_count,
  rate_limit_window_seconds
) values (
  '00000000-0000-4000-8000-000000000002',
  'anonymous.match.v1',
  'moon.nhan-duyen.v1',
  'disabled',
  30,
  60
);
