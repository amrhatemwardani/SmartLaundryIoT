/* Student signup with a Supabase email confirmation link, and password recovery. */
(function(){
 const byId=id=>document.getElementById(id);
 const msg=(id,text,isError=false)=>{const el=byId(id);if(!el)return;el.innerHTML=text;el.classList.remove('success','error');el.classList.add(isError?'error':'success','show')};
 const egyptianPhoneE164=(raw,optional=false)=>{const digits=String(raw||'').replace(/\D/g,'');if(optional&&!digits)return '';if(!/^01[0125]\d{8}$/.test(digits))throw new Error('Enter an Egyptian mobile number with 11 digits, starting 010, 011, 012, or 015.');return '+20'+digits.slice(1)};
 const authErrorText=error=>{const code=String(error?.code||'').toLowerCase(),detail=String(error?.message||'').toLowerCase();if(detail.includes('525')||detail.includes('unauthorized ip address'))return 'Brevo blocked the SMTP connection. Check the Brevo Authorized IP alert for the source IP used by Supabase, then retry.';if(detail.includes('535')||detail.includes('authentication failed'))return 'Brevo rejected the SMTP credentials. Verify the SMTP login and replace the exposed SMTP key in Supabase settings.';if(detail.includes('sender')&&(detail.includes('invalid')||detail.includes('verify')||detail.includes('reject')))return 'Brevo rejected the sender address. Verify that sender in Brevo and select it in Supabase SMTP settings.';if(code==='email_address_not_authorized'||detail.includes('email address not authorized'))return 'Supabase default email can only reach project team addresses. Configure custom SMTP to send confirmation links to student addresses.';if(code==='over_email_send_rate_limit'||detail.includes('email rate limit')||error?.status===429)return 'Supabase email limit reached. Wait before retrying, then check the project email limit and Brevo sending quota.';return error?.message||'Could not complete the request. Please try again.'};
 const signup=byId('signupForm');
 if(signup)signup.addEventListener('submit',async e=>{
  e.preventDefault();const button=signup.querySelector('[type=submit]');button.disabled=true;
  try{
   const d=new FormData(signup),email=String(d.get('email')).trim().toLowerCase();
   if(!/^[a-z0-9._%+-]+@zewailcity\.edu\.eg$/i.test(email))throw new Error('Use your @zewailcity.edu.eg email.');
   const phone=egyptianPhoneE164(d.get('phone')),whatsapp=egyptianPhoneE164(d.get('whatsapp'),true);
   if(String(d.get('password'))!==String(byId('confirm').value))throw new Error('Passwords do not match.');
   if(!byId('privacyAccepted').checked||!byId('termsAccepted').checked)throw new Error('Read and accept both notices.');
   const client=await ZCSupabase.ready();const {data,error}=await client.auth.signUp({email,password:String(d.get('password')),options:{emailRedirectTo:location.origin+'/login.html?verified=1',data:{full_name:String(d.get('name')).trim(),university_id:String(d.get('university_id')).trim(),major:String(d.get('major')).trim(),age:Number(d.get('age')),dorm_class:String(d.get('dorm')),phone_number:phone,whatsapp_number:whatsapp,privacy_accepted:true,terms_accepted:true}}});
   if(error)throw error;
   if(data?.user&&Array.isArray(data.user.identities)&&data.user.identities.length===0){
    throw new Error('This email is already registered and verified. Please sign in instead.');
   }
   window.signupEmail=email;sessionStorage.setItem('zcSignupEmail',email);byId('maskedEmail').textContent=email.replace(/^(.{2}).*(@.*)$/,'$1••••$2');msg('signupStatus','6-digit OTP code sent. Check your university inbox and enter the code below.');activateStep(2);
  }catch(error){msg('signupStatus',authErrorText(error),true)}finally{button.disabled=false}
 });
 const otpForm=byId('otpForm');
 if(otpForm)otpForm.addEventListener('submit',async e=>{
  e.preventDefault();const button=otpForm.querySelector('[type=submit]');button.disabled=true;
  try{
   const email=window.signupEmail||sessionStorage.getItem('zcSignupEmail');
   if(!email)throw new Error('Return to the account form and submit it again.');
   const token=String(byId('otpCode')?.value||'').replace(/\D/g,'');
   if(token.length!==6)throw new Error('Enter the 6-digit OTP code from your email.');
   const client=await ZCSupabase.ready();
   const {error}=await client.auth.verifyOtp({email,token,type:'signup'});
   if(error)throw error;
   sessionStorage.removeItem('zcSignupEmail');
   msg('verifyStatus','Email verified! Waiting for supervisor approval.');
   activateStep(3);
  }catch(error){msg('verifyStatus',authErrorText(error),true)}finally{button.disabled=false}
 });
 window.sendConfirmationAgain=async function(){const button=byId('resendConfirmation');if(button)button.disabled=true;try{const email=window.signupEmail||sessionStorage.getItem('zcSignupEmail');if(!email)throw new Error('Return to the account form and submit it again.');const client=await ZCSupabase.ready();const {error}=await client.auth.resend({type:'signup',email});if(error)throw error;msg('verifyStatus','A new 6-digit OTP code was sent. Use the newest email.')}catch(error){msg('verifyStatus',authErrorText(error),true)}finally{if(button)button.disabled=false}};
 const recovery=byId('form');if(recovery&&byId('email'))recovery.addEventListener('submit',async e=>{
   e.preventDefault();
   const button=recovery.querySelector('button, [type=submit]');
   if(button){ button.disabled=true; button.textContent='Sending... / جاري الإرسال...'; }
   try{
     const email=byId('email').value.trim().toLowerCase();
     if(!email.endsWith('@zewailcity.edu.eg'))throw new Error('Enter your Zewail City university email (@zewailcity.edu.eg). / يرجى إدخال البريد الجامعي لمدينة زويل.');
     const client=await ZCSupabase.ready();
     const {error}=await client.auth.resetPasswordForEmail(email,{redirectTo:location.origin+'/reset-password.html'});
     if(error)throw error;
     sessionStorage.setItem('zcRecoveryEmail',email);
     msg('msg','✅ Reset instructions sent to your university inbox! Click the link in your email OR enter the 6-digit OTP code below.<br><span style="display:block;margin-top:4px">تم إرسال تعليمات إعادة تعيين كلمة المرور إلى بريدك الجامعي.</span>',false);
     const otpBox=byId('recoveryOtpForm');
     if(otpBox) otpBox.hidden=false;
   }catch(error){
     msg('msg',authErrorText(error)||error.message||'Could not send reset instructions.',true);
   }finally{
     if(button){ button.disabled=false; button.textContent='Send reset code / إرسال الرمز'; }
   }
 });
 const recoveryOtpForm=byId('recoveryOtpForm');
 if(recoveryOtpForm)recoveryOtpForm.addEventListener('submit',async e=>{
   e.preventDefault();
   const btn=byId('verifyRecoveryBtn');
   if(btn) btn.disabled=true;
   try{
     const email=(byId('email')?.value||sessionStorage.getItem('zcRecoveryEmail')||'').trim().toLowerCase();
     const token=String(byId('recoveryOtpCode')?.value||'').replace(/\D/g,'');
     if(!email) throw new Error('Enter your university email first.');
     if(token.length!==6) throw new Error('Enter the 6-digit OTP code from your email.');
     const client=await ZCSupabase.ready();
     const {error}=await client.auth.verifyOtp({email,token,type:'recovery'});
     if(error) throw error;
     sessionStorage.removeItem('zcRecoveryEmail');
     msg('recoveryOtpMsg','✅ Verified! Redirecting to choose a new password...',false);
     setTimeout(()=>location.assign('reset-password.html'),600);
   }catch(error){
     msg('recoveryOtpMsg',authErrorText(error)||error.message||'Invalid or expired OTP code.',true);
   }finally{
     if(btn) btn.disabled=false;
   }
 });
 const resendRecoveryBtn=byId('resendRecoveryBtn');
 if(resendRecoveryBtn)resendRecoveryBtn.addEventListener('click',async()=>{
   resendRecoveryBtn.disabled=true;
   try{
     const email=(byId('email')?.value||sessionStorage.getItem('zcRecoveryEmail')||'').trim().toLowerCase();
     if(!email.endsWith('@zewailcity.edu.eg')) throw new Error('Enter your @zewailcity.edu.eg email first.');
     const client=await ZCSupabase.ready();
     const {error}=await client.auth.resetPasswordForEmail(email,{redirectTo:location.origin+'/reset-password.html'});
     if(error) throw error;
     msg('recoveryOtpMsg','✅ A new reset code was sent to your university email.',false);
   }catch(error){
     msg('recoveryOtpMsg',authErrorText(error)||error.message||'Could not resend reset code.',true);
   }finally{
     resendRecoveryBtn.disabled=false;
   }
 });
 const reset=byId('resetPasswordForm');if(reset)reset.addEventListener('submit',async e=>{
   e.preventDefault();
   const button=reset.querySelector('button, [type=submit]');
   if(button)button.disabled=true;
   try{
     const password=byId('newPassword').value;
     if(password!==byId('confirmPassword').value)throw new Error('Passwords do not match.');
     const client=await ZCSupabase.ready();
     const {error}=await client.auth.updateUser({password});
     if(error)throw error;
     msg('resetMessage','Password updated successfully! Redirecting to sign in...');
     setTimeout(()=>location.assign('login.html?reset=1'),1500);
   }catch(error){
     msg('resetMessage',authErrorText(error)||error.message||'Could not update your password.');
   }finally{
     if(button)button.disabled=false;
   }
 });
})();
