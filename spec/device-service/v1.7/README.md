# Device service 1.7

Adds the optional `work` block to the device record (`device_service.response` and each row of `device_services.list.response`):
the platform's `work.enrollment.facts` of `atum.work-route/1` (spec/work-route/v1), identical in shape. Absent means Work is not ready on
that Mac: an older Mac, a route not yet prepared, an audience tag not yet provisioned or no Access settings. A consumer that does not know
the block ignores it; 1.6 consumers keep working. The hostname, audience tag, team domain and Client ID(s) are platform-owned and are never
accepted from a client; the Mac reports its socket path, route epoch and consent through the Work operations of the same route
(`work_enroll`, spec/work-route/v1). The block carries no secret: the shared edge token's secret never enters the platform (decision D20).
Versions 1.3 to 1.6 and every inherited fixture remain immutable. The inherited frame profile stays 1.2.
