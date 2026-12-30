"use client";

import { useCallback, useEffect, useState } from "react";

export type Contact = {
  contact_user_id: string;
  alias: string | null;
  display_name: string;
  handle: string;
  created_at: string;
};

export function useContacts() {
  const [contacts, setContacts] = useState<Contact[]>([]);
  const [loading, setLoading] = useState(true);

  const refresh = useCallback(async () => {
    const response = await fetch("/api/contacts");
    if (!response.ok) { setLoading(false); return; }
    const body = await response.json() as { contacts: Contact[] };
    setContacts(body.contacts); setLoading(false);
  }, []);

  useEffect(() => { void refresh(); }, [refresh]);

  const rename = useCallback(async (contactUserId: string, alias: string) => {
    const response = await fetch("/api/contacts", {
      method: "PATCH", headers: { "content-type": "application/json" },
      body: JSON.stringify({ contact_user_id: contactUserId, alias: alias.trim() || null }),
    });
    if (!response.ok) return false;
    setContacts((current) => current.map((contact) => contact.contact_user_id === contactUserId ? { ...contact, alias: alias.trim() || null } : contact));
    return true;
  }, []);

  return { contacts, loading, refresh, rename };
}
