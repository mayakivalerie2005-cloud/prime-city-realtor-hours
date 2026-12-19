const url = process.env.SUPABASE_URL;
const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
const webhook = process.env.DISCORD_WEBHOOK_URL;
if (!url || !key || !webhook) throw new Error('Missing SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, or DISCORD_WEBHOOK_URL secret.');
const headers = { apikey: key, Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' };
const request = async (path, options={}) => {
  const r=await fetch(`${url}/rest/v1/${path}`,{headers,...options});
  if(!r.ok) throw new Error(`Supabase request failed (${r.status}): ${await r.text()}`);
  if(r.status===204) return null;
  return r.json();
};
// GitHub cron: Sunday 19:00 UTC = 20:00 WAT.
const now = new Date();
const wat = new Date(now.getTime()+60*60*1000);
const day = (wat.getUTCDay()+6)%7;
const monday = new Date(Date.UTC(wat.getUTCFullYear(),wat.getUTCMonth(),wat.getUTCDate()-day));
const sunday = new Date(monday); sunday.setUTCDate(sunday.getUTCDate()+6);
const fmt = d => d.toISOString().slice(0,10);
const weekStart=fmt(monday), weekEnd=fmt(sunday);
const result = await request('rpc/admin_refresh_weekly_payroll', {
  method:'POST',
  body:JSON.stringify({p_week_start:weekStart,p_week_end:weekEnd,p_through_date:weekEnd})
});
if(!result?.success) throw new Error(result?.message||'Weekly payroll refresh failed.');
const managerPayroll = await request('rpc/admin_generate_property_manager_payroll', {
  method:'POST',
  body:JSON.stringify({})
});
if(!managerPayroll?.success) throw new Error(managerPayroll?.message||'Property Manager salary payroll generation failed.');
console.log(`Property Manager payroll generated for ${managerPayroll.week_start}–${managerPayroll.week_end}. New statements: ${managerPayroll.rows_created}.`);
const headManagementPayroll = await request('rpc/admin_generate_head_management_payroll', {
  method:'POST',
  body:JSON.stringify({})
});
if(!headManagementPayroll?.success) throw new Error(headManagementPayroll?.message||'Head management bonus payroll generation failed.');
console.log(`Head management bonus payroll generated for ${headManagementPayroll.week_start}–${headManagementPayroll.week_end}. New statements: ${headManagementPayroll.rows_created}.`);
const agentBonusPayroll = await request('rpc/admin_generate_agent_bonus_payroll', {
  method:'POST',
  body:JSON.stringify({})
});
if(!agentBonusPayroll?.success) throw new Error(agentBonusPayroll?.message||'Estate Agent performance bonus payroll generation failed.');
console.log(`Estate Agent performance bonus payroll generated for ${agentBonusPayroll.week_start}–${agentBonusPayroll.week_end}. Agent payroll rows updated: ${agentBonusPayroll.rows_updated}.`);

const runRows=await request(`payroll_runs?week_start=eq.${weekStart}&select=id,discord_report_sent_at`);
if(!runRows.length) throw new Error('Payroll summary was not found after refresh.');
const run=runRows[0];
if(run.discord_report_sent_at){
  console.log(`Payroll ${weekStart} was refreshed; the Sunday Discord report was already sent at ${run.discord_report_sent_at}.`);
  process.exit(0);
}
const rows=result.breakdown||[];
const fmtMoney=n=>new Intl.NumberFormat('en-NG',{style:'currency',currency:'USD',maximumFractionDigits:2}).format(Number(n||0));
const managerRows=await request(`property_manager_payroll_rows?week_start=eq.${weekStart}&select=base_salary,bonus_amount,total_amount,payment_status,agents(name)`);
const managerTotal=managerRows.reduce((sum,row)=>sum+Number(row.total_amount||0),0);
const agentPayrollRows=await request(`payroll_agent_rows?week_start=eq.${weekStart}&select=properties_sold,sales_total,commission_total,bonus_amount,performance_score,head_management_score,head_management_bonus_amount,payment_status,agents(name)`);
const headRows=agentPayrollRows.filter(row=>row.head_management_score!==null||Number(row.head_management_bonus_amount||0)>0);
const headManagementTotal=headRows.reduce((sum,row)=>sum+Number(row.head_management_bonus_amount||0),0);
const agentBonusTotal=agentPayrollRows.reduce((sum,row)=>sum+Number(row.bonus_amount||0),0);
const agentPayrollTotal=agentPayrollRows.reduce((sum,row)=>sum+Number(row.commission_total||0)+Number(row.bonus_amount||0)+Number(row.head_management_bonus_amount||0),0);
const agentPayrollLines=agentPayrollRows.length
  ? agentPayrollRows.map(row=>`**${row.agents?.name||'Estate Agent'}** — ${row.properties_sold} sold · Commission ${fmtMoney(row.commission_total)} · Bonus ${fmtMoney(row.bonus_amount)} · Head bonus ${fmtMoney(row.head_management_bonus_amount)} · **Total ${fmtMoney(Number(row.commission_total||0)+Number(row.bonus_amount||0)+Number(row.head_management_bonus_amount||0))}** · ${String(row.payment_status).toUpperCase()}`).join('\n')
  : 'No Estate Agent payroll statements configured this week.';
const headLines=headRows.length
  ? headRows.map(row=>`**${row.agents?.name||'Head of Real Estate'}** — Score ${row.head_management_score==null?'Awaiting review':Number(row.head_management_score).toFixed(2)+'/5'} · Management bonus **${fmtMoney(row.head_management_bonus_amount)}** · ${String(row.payment_status).toUpperCase()}`).join('\\n')
  : 'No Head of Real Estate management bonus statement configured this week.';
const managerLines=managerRows.length
  ? managerRows.map(row=>`**${row.agents?.name||'Property Manager'}** — Base ${fmtMoney(row.base_salary)} · Bonus ${fmtMoney(row.bonus_amount)} · Total **${fmtMoney(row.total_amount)}** · ${String(row.payment_status).toUpperCase()}`).join('\n')
  : 'No Property Manager salary statements configured this week.';
const lines=rows.length?rows.map(a=>`**${a.agent}** — ${a.properties_sold} sold · Sales ${fmtMoney(a.sales_total)} · Commission **${fmtMoney(a.commission_total)}**`).join('\n'):'No confirmed property sales this week.';
const content=`👑 **PRIME CITY REAL ESTATE**\\n📊 **WEEKLY PAYROLL · FINAL**\\nWeek: ${weekStart} to ${weekEnd} (WAT)\\n\\n**STAFF SALES PAYROLL (COMMISSION + PERFORMANCE BONUSES)**\\n${agentPayrollLines}\\n**TOTAL ESTATE AGENT PAYOUT: ${fmtMoney(agentPayrollTotal)}**\\n\\n**PROPERTY MANAGEMENT SALARIES**\\n${managerLines}\\n**TOTAL PROPERTY MANAGEMENT PAYOUT: ${fmtMoney(managerTotal)}**\\n\\n**HEAD OF REAL ESTATE MANAGEMENT BONUS**\\n${headLines}\\n**TOTAL HEAD MANAGEMENT BONUS: ${fmtMoney(headManagementTotal)}**\\n\\n**BUSINESS TOTALS**\\nProperties sold: **${result.properties_sold}**\\nTotal sales: **${fmtMoney(result.sales_total)}**\\nCommission rate: **5%**\\n**COMBINED PAYROLL: ${fmtMoney(agentPayrollTotal+managerTotal)}**`;
const discord=await fetch(webhook,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({content})});
if(!discord.ok) throw new Error(`Discord webhook failed (${discord.status}): ${await discord.text()}`);
const queued=await fetch(`${url}/rest/v1/rpc/queue_prime_city_payroll_generated`,{
  method:'POST',headers,body:JSON.stringify({
    p_week_start:weekStart,p_week_end:weekEnd,p_properties:result.properties_sold,
    p_sales:result.sales_total,p_commission:result.commission_total
  })
});
if(!queued.ok) throw new Error(`Could not queue payroll notification (${queued.status}): ${await queued.text()}`);
const dispatch=await fetch(`${url}/functions/v1/agent-discord-notifications`,{method:'POST',headers});
if(!dispatch.ok) throw new Error(`Discord notification dispatch failed (${dispatch.status}): ${await dispatch.text()}`);
await request(`payroll_runs?id=eq.${run.id}`,{
  method:'PATCH',
  headers:{Prefer:'return=minimal'},
  body:JSON.stringify({discord_report_sent_at:new Date().toISOString()})
});
console.log(`Final payroll refreshed and posted for ${weekStart}–${weekEnd}. Notifications: ${await dispatch.text()}`);
