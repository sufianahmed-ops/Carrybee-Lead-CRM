import { NextResponse } from 'next/server';
import { createClient } from '@/lib/supabase/server';

export async function GET(request: Request) {
  const { searchParams, origin } = new URL(request.url);
  const supabase = await createClient();
  const code = searchParams.get('code');

  // PKCE links return a short-lived code, which must be exchanged server-side
  // so the session cookies survive the redirect to the password form.
  if (code) {
    const { error } = await supabase.auth.exchangeCodeForSession(code);
    if (!error) return NextResponse.redirect(`${origin}/update-password`);
  }

  // Some invite/recovery templates and older links return a token hash instead
  // of a PKCE code. Verify only password-setting link types; never accept an
  // arbitrary type from the URL.
  const tokenHash = searchParams.get('token_hash');
  const type = searchParams.get('type');
  if (tokenHash && (type === 'invite' || type === 'recovery')) {
    const { error } = await supabase.auth.verifyOtp({ token_hash: tokenHash, type });
    if (!error) return NextResponse.redirect(`${origin}/update-password`);
  }

  return NextResponse.redirect(`${origin}/login?error=invite`);
}
