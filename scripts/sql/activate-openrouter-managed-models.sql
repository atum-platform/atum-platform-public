-- Operator step AFTER 0114, the reviewed cloud build, runtime key injection and
-- provider acceptance. Existing reservations keep their native snapshots.
begin;
select singleton from atum.owner_managed_model_control where singleton for update;
-- Workspace-restricted source data (Gmail and Calendar) must use this
-- exact Vertex ZDR endpoint. `only` + `allow_fallbacks:false` is applied by
-- the managed edge; do not change this to a base Google route or auto-routing.
update atum.owner_managed_model_aliases set
  provider='openrouter', provider_route='google-vertex/global',
  provider_model='google/gemini-2.5-flash',
  provider_price_book_version='openrouter-google-vertex-global-gemini25flash-2026-09-09-usd',
  alias_version='binh-minh-workspace-gemini25flash-2026-09-09.1',
  rate_cache_hit_100_picodollars=300, rate_cache_miss_100_picodollars=3000,
  rate_output_100_picodollars=25000, updated_at=now(),
  updated_reason='owner_approved_workspace_restricted_gemini_route'
where access_alias='binh-minh';
update atum.owner_managed_model_aliases set
  provider='openrouter', provider_route='together',
  provider_model='deepseek/deepseek-v4-pro-0813',
  provider_price_book_version='openrouter-together-pro0813-2026-09-09-usd',
  alias_version='nguyet-thuc-openrouter-2026-09-09.1',
  rate_cache_hit_100_picodollars=1300, rate_cache_miss_100_picodollars=13200,
  rate_output_100_picodollars=39600, updated_at=now(),
  updated_reason='owner_approved_openrouter_migration'
where access_alias='nguyet-thuc';
commit;
