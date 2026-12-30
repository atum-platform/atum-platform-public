import { loadEnv } from '@medusajs/framework/utils';
import { withMercur } from '@mercurjs/core';
import fs from 'fs';
import path from 'path';

loadEnv(process.env.NODE_ENV || 'development', process.cwd());

// Only the hoisted build tools in the source workspace may load without secrets.
// A runtime entrypoint can have the same basename or arguments as a CLI.
const isStaticBuildInvocation = (): boolean => {
  if (process.env.DATABASE_URL || process.argv.length !== 3) return false;
  const [, script, command] = process.argv;
  const modules = path.resolve(__dirname, '../../node_modules');
  try {
    const entry = fs.realpathSync(script);
    return (command === 'build' && (
      entry === path.join(modules, 'vite/bin/vite.js') ||
      entry === path.join(modules, '@medusajs/cli/cli.js')
    )) || (command === 'codegen' && entry === path.join(modules, '@mercurjs/cli/dist/index.js'));
  } catch {
    return false;
  }
};

const resolveHttpSecret = (name: 'JWT_SECRET' | 'COOKIE_SECRET'): string => {
  const value = process.env[name]?.trim();
  if (value && (process.env.NODE_ENV !== 'production' || value !== 'supersecret')) {
    return value;
  }
  if (process.env.NODE_ENV === 'production' && !isStaticBuildInvocation()) {
    throw new Error(`${name} must be set to a non-default secret when NODE_ENV=production`);
  }
  return 'supersecret';
};

// Resolves runtime config for Medusa API without unused admin/vendor UI bundles.

module.exports = withMercur({
  projectConfig: {
    databaseUrl: process.env.DATABASE_URL,
    redisUrl: process.env.REDIS_URL,
    // One shared instance runs the API and recovery jobs for this launch.
    workerMode: (process.env.MEDUSA_WORKER_MODE || 'shared') as 'shared' | 'worker' | 'server',
    mercur: {
      // Mercur 2.3.5's only runtime patch targets @medusajs/core-flows <2.21.0
      // for multi-seller cart shipping-method cleanup (mercurjs/mercur#1442).
      // Medusa cart checkout is closed in Atum (all sales go through /atum-store/purchases),
      // so skipping this patch keeps Medusa 2.22.7 compatible with Mercur 2.3.5.
      disabledPatches: ['@medusajs+core-flows@2.18.0.patch'],
    },
    http: {
      storeCors: process.env.STORE_CORS!,
      adminCors: process.env.ADMIN_CORS!,
      vendorCors: process.env.VENDOR_CORS!,
      authCors: process.env.AUTH_CORS!,
      jwtSecret: resolveHttpSecret('JWT_SECRET'),
      cookieSecret: resolveHttpSecret('COOKIE_SECRET'),
    }
  },
  featureFlags: {
    seller_registration: true
  },
  modules: [
    // The production kit requires its private persistent Redis service.
    // Local/disposable proofs without Redis retain Medusa's development modules.
    ...(process.env.REDIS_URL ? [
      {
        resolve: '@medusajs/medusa/event-bus-redis',
        options: { redisUrl: process.env.REDIS_URL },
      },
      {
        resolve: '@medusajs/medusa/workflow-engine-redis',
        options: { redis: { redisUrl: process.env.REDIS_URL } },
      },
      {
        resolve: '@medusajs/medusa/locking',
        options: {
          providers: [{
            resolve: '@medusajs/medusa/locking-redis',
            id: 'locking-redis',
            is_default: true,
            options: { redisUrl: process.env.REDIS_URL },
          }],
        },
      },
    ] : []),
    {
      // Principal-native catalog, durable purchases, and entitlement recovery.
      // Its database tables are owned by src/modules/atum-store/migrations.
      resolve: "./src/modules/atum-store",
    },
    {
      // @mercurjs/core registers a global GET dashboardMiddleware that resolves
      // ADMIN_UI and VENDOR_UI and calls service.getApp() unless disable is true,
      // and DashboardBase.onApplicationStart() joins options.appDir unconditionally.
      resolve: '@mercurjs/core/modules/admin-ui',
      options: {
        disable: true,
        appDir: path.join(__dirname, 'disabled-admin-ui'),
        path: '/dashboard',
      },
    },
    {
      resolve: '@mercurjs/core/modules/vendor-ui',
      options: {
        disable: true,
        appDir: path.join(__dirname, 'disabled-vendor-ui'),
        path: '/seller',
      },
    },
    {
      resolve: '@medusajs/medusa/file',
      options: {
        providers: [
          {
            resolve: '@medusajs/medusa/file-local',
            id: 'local',
            options: {
              // The local provider bakes this into every uploaded file URL.
              // It must be the publicly reachable origin in production, or
              // images resolve to localhost and render broken.
              backend_url: process.env.FILE_BACKEND_URL || 'http://localhost:9000/static',
            },
          },
        ],
      },
    },
    {
      // Atum: buyers pay in Protons through the ledger (spec/proton-ledger/v1).
      resolve: '@medusajs/medusa/payment',
      options: {
        providers: [{ resolve: './src/modules/proton-payment', id: 'proton' }],
      },
    },
  ],
});
