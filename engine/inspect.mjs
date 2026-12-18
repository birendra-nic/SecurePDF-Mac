import { validatePdfFile } from './vendor/pdf-validator.mjs';
// Fixed adapter; neither module names nor commands come from IPC.
try {
  const result = await validatePdfFile(process.argv[2], { maxBytes: 104857600, maxPages: 1000, maxObjects: 100000 });
  console.log(JSON.stringify({result}));
} catch (error) {
  console.log(JSON.stringify({error: {code: /^[A-Z_]+$/.test(error.code || '') ? error.code : 'INSPECTION_FAILED', message: 'Document inspection was rejected.'}}));
  process.exitCode = 1;
}
