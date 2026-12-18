"""Offline native-qpdf security adapter. Passwords enter stdin only, never files/argv/logs."""
import json,os,resource,selectors,stat,subprocess,sys,time,uuid
from pathlib import Path
MAX=104857600
class Rejected(Exception):pass
def fail(code):raise Rejected(code)
def fixed(root,name):
 p=root/name;s=p.lstat()
 if not stat.S_ISREG(s.st_mode) or p.is_symlink() or s.st_size>MAX:fail('PDF_INPUT_LIMIT')
 return p
def call(helper,job):
 # The job is held only in memory and /dev/stdin. qpdf does not interpret '-'
 # as stdin for --job-json-file on the qualified version.
 p=subprocess.Popen([str(helper),'--job-json-file=/dev/stdin'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,env={'PATH':'/usr/bin:/bin','LANG':'en_US.UTF-8'})
 try:
  p.stdin.write(json.dumps(job).encode());p.stdin.close()
  selector=selectors.DefaultSelector();selector.register(p.stdout,selectors.EVENT_READ,'out');selector.register(p.stderr,selectors.EVENT_READ,'err')
  data={'out':bytearray(),'err':bytearray()};deadline=time.monotonic()+110
  while selector.get_map():
   if time.monotonic()>deadline:fail('SECURITY_TIMEOUT')
   for key,_ in selector.select(.1):
    block=os.read(key.fileobj.fileno(),16384)
    if not block:selector.unregister(key.fileobj);continue
    data[key.data]+=block
    if len(data[key.data])>262144:fail('SECURITY_RESPONSE_LIMIT')
  code=p.wait()
  if code:
   error=data['err'].lower()
   if b'invalid password' in error:fail('WRONG_PASSWORD')
   if (b'unsupported' in error or b'unknown' in error) and (b'encrypt' in error or b'security' in error):fail('UNSUPPORTED_ENCRYPTION')
   fail('PDF_SECURITY_FAILED')
  return bytes(data['out'])
 finally:
  if p.poll() is None:p.kill();p.wait()
  p.stdout.close();p.stderr.close()
def inspect(helper,path,password):
 response=json.loads(call(helper,{'inputFile':str(path),'password':password,'json':'2','jsonKey':['encrypt']}))['encrypt']
 params=response.get('parameters',{});caps=response.get('capabilities',{})
 # Never return the native JSON wholesale: it can contain recovered passwords
 # or keys for legacy encryption. Only this exact non-secret schema leaves us.
 return {'encrypted':response.get('encrypted') is True,'owner':response.get('ownerpasswordmatched') is True,'user':response.get('userpasswordmatched') is True,'bits':params.get('bits',0),'revision':params.get('R',0),'method':params.get('streammethod','none'),'permissions':{k:caps.get(k) is True for k in ['accessibility','extract','modifyannotations','modifyassembly','modifyforms','modifyother','printhigh','printlow']}}
def main():
 try:os.setsid()
 except OSError:pass
 resource.setrlimit(resource.RLIMIT_CPU,(110,110));resource.setrlimit(resource.RLIMIT_FSIZE,(MAX,MAX));resource.setrlimit(resource.RLIMIT_CORE,(0,0))
 request_id='';root=None;owned=False
 def emit(status,**kwargs):print(json.dumps({'protocolVersion':1,'requestId':request_id,'status':status,'result':None,'warnings':[],'error':None,**kwargs}),flush=True)
 try:
  if len(sys.argv)!=3:fail('INVALID_REQUEST')
  root=Path(sys.argv[1]);s=root.lstat()
  if root!=root.resolve() or root.parent!=Path('/private/tmp') or not root.name.startswith(('SecurePDF-','SPO-','SPSEC-')) or not stat.S_ISDIR(s.st_mode) or stat.S_IMODE(s.st_mode)!=0o700 or s.st_uid!=os.getuid():fail('INVALID_WORKSPACE')
  helper=Path(sys.argv[2]);hs=helper.stat()
  if not stat.S_ISREG(hs.st_mode) or not os.access(helper,os.X_OK):fail('SECURITY_ENGINE_UNAVAILABLE')
  data=sys.stdin.buffer.readline(16385)
  if len(data)>16384:fail('INVALID_REQUEST')
  r=json.loads(data);candidate=r.get('requestId','');uuid.UUID(candidate);request_id=candidate
  if set(r)!= {'protocolVersion','requestId','command','input','options'} or type(r['protocolVersion']) is not int or r['protocolVersion']!=1 or r['options']!={}:fail('INVALID_REQUEST')
  command=r['command'];values=r['input']
  if command not in ['pdf_unlock','pdf_encrypt']:fail('COMMAND_UNSUPPORTED')
  if not isinstance(values,dict):fail('INVALID_REQUEST')
  expected={'password'} if command=='pdf_unlock' else {'userPassword','ownerPassword','print','extract','annotations','assembly','forms','changes'}
  if set(values)!=expected or not all(isinstance(v,str) for v in values.values()):fail('INVALID_REQUEST')
  for key in ['password'] if command=='pdf_unlock' else ['userPassword','ownerPassword']:
   if '\0' in values[key] or len(values[key].encode())>127:fail('PASSWORD_LIMIT')
  for name in ['output.pdf','verified.pdf']:
   if (root/name).exists() or (root/name).is_symlink():fail('OUTPUT_EXISTS')
  source=fixed(root,'input.pdf');output=root/'output.pdf'
  owned=True
  emit('progress',progress=.1)
  if command=='pdf_unlock':
   security=inspect(helper,source,values['password'])
   call(helper,{'inputFile':str(source),'password':values['password'],'outputFile':str(output),'decrypt':''})
  else:
   if not values['userPassword'] or not values['ownerPassword'] or values['userPassword']==values['ownerPassword']:fail('PASSWORDS_REQUIRED')
   if values['print'] not in ['none','low','full'] or any(values[k] not in ['y','n'] for k in ['extract','annotations','assembly','forms','changes']):fail('INVALID_REQUEST')
   call(helper,{'inputFile':str(source),'outputFile':str(output),'encrypt':{'userPassword':values['userPassword'],'ownerPassword':values['ownerPassword'],'256bit':{'print':values['print'],'extract':values['extract'],'annotate':values['annotations'],'assemble':values['assembly'],'form':values['forms'],'modifyOther':values['changes']}}})
   security=inspect(helper,output,values['userPassword'])
   owner=inspect(helper,output,values['ownerPassword'])
   if not security['encrypted'] or security['bits']!=256 or security['revision']!=6 or not security['user'] or security['owner'] or not owner['owner']:fail('ENCRYPTION_VERIFICATION_FAILED')
   expected_caps={'extract':values['extract']=='y','modifyannotations':values['annotations']=='y','modifyassembly':values['assembly']=='y','modifyforms':values['forms']=='y','modifyother':values['changes']=='y','printlow':values['print']!='none','printhigh':values['print']=='full'}
   if any(security['permissions'][k]!=v for k,v in expected_caps.items()):fail('PERMISSION_VERIFICATION_FAILED')
   call(helper,{'inputFile':str(output),'password':values['ownerPassword'],'outputFile':str(root/'verified.pdf'),'decrypt':''})
   fixed(root,'verified.pdf')
  fixed(root,'output.pdf');os.chmod(output,0o600)
  emit('success',result={'security':security,'engine':'native qpdf'})
 except Rejected as error:
  if root and owned:
   for name in ['output.pdf','verified.pdf']:
    try:(root/name).unlink()
    except OSError:pass
  emit('error',error={'code':str(error),'message':'PDF security operation failed; the original and destination were not replaced.'})
 except Exception:
  if root and owned:
   for name in ['output.pdf','verified.pdf']:
    try:(root/name).unlink()
    except OSError:pass
  emit('error',error={'code':'PDF_SECURITY_FAILED','message':'The PDF security operation could not be verified.'})
if __name__=='__main__':main()
