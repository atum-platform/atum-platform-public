import { Module } from "@medusajs/framework/utils";
import AtumStoreService, { ATUM_STORE_MODULE } from "./service";

export { ATUM_STORE_MODULE };
export default Module(ATUM_STORE_MODULE, { service: AtumStoreService });
