# `atum.device-service/3`

This major freezes the device boundary for the Phase 1 persistent cloud computer. The requested
`device-service/2` number is unavailable: commit `c457c751` already reserved it for the historical
N-way Mac migration contract, so this independently incompatible wire uses **3**.

Cloud computers enroll as `platform=linux`, `hosting=cloud` through platform workload identity;
they do not fabricate Secure Enclave keys. Every effectful request is signed, owner/agent/computer
bound, command-ID keyed, expiry bounded and replay checked. Capability negotiation includes browser
routing, durable jobs, watch and control. Durable job states are exactly `running`,
`waiting_authority`, `interrupted`, `recovering`, `completed`, `stopped`, and `uncertain`.
Unknown effect outcomes remain honest and are not converted to success or blindly retried.

One placement attachment wins by platform CAS epoch plus host lock. Runtime and attachment epochs
fence stale traffic. Owner watch is read-only; takeover increments the control revision and grants
exclusive screen-input authority without transferring the computer lease. Old v1/v1.1 Mac device
connections continue on the old hub; they do not gain v3 cloud features.
