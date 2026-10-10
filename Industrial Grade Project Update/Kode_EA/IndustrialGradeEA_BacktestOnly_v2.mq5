#property strict
#property version   "2.00"
#property description "Industrial Grade EA v2 - tester only; bar-driven signals/trailing; sampled equity locks."
#property description "Real-tick compatible; no martingale, grid, or HFT; notional exposure capped at equity."

#include <Trade/Trade.mqh>
CTrade trade;

// All signals use completed candles. This EA never places trades outside the MT5 Strategy Tester.
input ulong           InpMagic                    = 26092202;
input ENUM_TIMEFRAMES InpSignalTF                 = PERIOD_H1;
input double          InpRiskPct                  = 0.40;  // % current equity at initial SL
input double          InpMaxNotionalPct           = 100.0; // cap nominal exposure at 100% of equity (no leverage)
input double          InpMaxMarginUsePct          = 15.0;  // extra margin safeguard
input double          InpHardMaxEquityDDPct       = 28.0;  // sampled peak-to-equity lock
input double          InpMonthlyProfitLockPct     = 4.0;
input double          InpMonthlyLossLockPct       = 5.0;
input int             InpFastEMA                  = 50;
input int             InpSlowEMA                  = 200;
input int             InpADXPeriod                = 14;
input double          InpMinADX                   = 20.0;
input int             InpATRPeriod                = 14;
input double          InpSL_ATR                   = 2.0;
input double          InpRewardRisk               = 2.0;
input int             InpBreakoutLookback         = 20;
input double          InpMaxSpreadATRFrac         = 0.08;
input double          InpTrailStartATR            = 2.25; // intentionally less aggressive than v1
input double          InpTrailATR                 = 1.75;
input int             InpTrailMinStepTicks        = 3;
input int             InpMinBarsBetweenEntries    = 3;
input int             InpRiskCheckSeconds         = 60;   // 0 means every tick; 60 favors speed
input int             InpDeviationPoints          = 20;
input int             InpMinTradesForTesterScore  = 80;

int hFast=INVALID_HANDLE, hSlow=INVALID_HANDLE, hADX=INVALID_HANDLE, hATR=INVALID_HANDLE;
datetime g_lastBar=0, g_nextBarCheck=0, g_lastEntryBar=0, g_nextRiskCheck=0;
int g_monthKey=-1;
double g_peakEquity=0.0, g_monthStartEquity=0.0;
bool g_monthLocked=false, g_hardLocked=false, g_warnCurrency=false;
double g_tickSize=0.0, g_point=0.0;
int g_digits=0, g_signalSeconds=0;
ulong g_startedMs=0, g_ticks=0, g_bars=0, g_riskChecks=0, g_trailRequests=0, g_entries=0;

int MonthKey(const datetime when)
{
   MqlDateTime d;
   TimeToStruct(when,d);
   return 100*d.year+d.mon;
}

// Snap all orders to the symbol's tradable tick size, not just quote digits.
double PriceOnTick(const double price, const bool up)
{
   if(g_tickSize<=0.0) return NormalizeDouble(price,g_digits);
   double steps=price/g_tickSize;
   double ticks=(up ? MathCeil(steps-1.e-9) : MathFloor(steps+1.e-9));
   return NormalizeDouble(ticks*g_tickSize,g_digits);
}

int VolumeDigits(const double step)
{
   for(int i=0;i<=8;i++)
      if(MathAbs(step*MathPow(10.0,i)-MathRound(step*MathPow(10.0,i)))<1.e-7)
         return i;
   return 8;
}

// Never round risk-based volume UP to broker minimum; skip trades that are too small.
double FloorVolume(const double proposed)
{
   double vmin=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double vmax=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(step<=0.0 || vmin<=0.0 || proposed+1.e-9<vmin) return 0.0;
   double lots=MathFloor(MathMin(vmax,proposed)/step+1.e-9)*step;
   lots=NormalizeDouble(lots,VolumeDigits(step));
   return (lots+1.e-9<vmin ? 0.0 : lots);
}

// Conservative single-symbol notional estimation in ACCOUNT currency.
// Supported without additional currency history when account currency equals
// either base currency or profit/quote currency (e.g. all FX in USD account),
// or when CFD profit currency equals deposit currency (e.g. USD-denominated NVDA).
// Unknown conversions fail closed rather than silently allowing leverage.
double NominalValueOneLot(const double entry)
{
   const double contract=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_CONTRACT_SIZE);
   const string base=SymbolInfoString(_Symbol,SYMBOL_CURRENCY_BASE);
   const string quote=SymbolInfoString(_Symbol,SYMBOL_CURRENCY_PROFIT);
   const string deposit=AccountInfoString(ACCOUNT_CURRENCY);
   if(contract<=0.0 || entry<=0.0) return 0.0;
   if(quote==deposit) return contract*entry;
   if(base==deposit) return contract;
   if(!g_warnCurrency)
   {
      PrintFormat("IGEA V2 no-leverage exposure conversion unknown: symbol=%s base=%s profit=%s account=%s. Trades skipped.",
                  _Symbol,base,quote,deposit);
      g_warnCurrency=true;
   }
   return 0.0;
}

bool HasOwnPosition()
{
   if(!PositionSelect(_Symbol)) return false;
   return (ulong)PositionGetInteger(POSITION_MAGIC)==InpMagic;
}

void CloseOwnPosition(const string reason)
{
   if(!HasOwnPosition()) return;
   if(!trade.PositionClose(_Symbol,(ulong)InpDeviationPoints))
      PrintFormat("IGEA V2 close rejected (%s): %u %s",reason,trade.ResultRetcode(),trade.ResultRetcodeDescription());
}

void UpdateRiskLocks(const datetime now)
{
   g_riskChecks++;
   int key=MonthKey(now);
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq<=0.0) return;
   if(key!=g_monthKey)
   {
      g_monthKey=key;
      g_monthStartEquity=eq;
      g_monthLocked=false;
   }
   if(eq>g_peakEquity) g_peakEquity=eq;
   if(g_peakEquity>0.0 && 100.0*(g_peakEquity-eq)/g_peakEquity>=InpHardMaxEquityDDPct)
   {
      g_hardLocked=true;
      CloseOwnPosition("sampled equity drawdown");
      return;
   }
   if(g_monthStartEquity>0.0)
   {
      double monthReturn=100.0*(eq-g_monthStartEquity)/g_monthStartEquity;
      if(monthReturn>=InpMonthlyProfitLockPct || monthReturn<=-InpMonthlyLossLockPct)
      {
         g_monthLocked=true;
         CloseOwnPosition("sampled monthly equity lock");
      }
   }
}

bool EntrySpacingOK()
{
   if(g_lastEntryBar==0) return true;
   int shift=iBarShift(_Symbol,InpSignalTF,g_lastEntryBar,true);
   return (shift<0 || shift>=InpMinBarsBetweenEntries);
}

bool ReadIndicators(double &fast,double &slow,double &adx,double &plusDI,double &minusDI,double &atr)
{
   double f[1],s[1],a[1],p[1],m[1],v[1];
   if(CopyBuffer(hFast,0,1,1,f)!=1) return false;
   if(CopyBuffer(hSlow,0,1,1,s)!=1) return false;
   if(CopyBuffer(hADX, 0,1,1,a)!=1) return false;
   if(CopyBuffer(hADX, 1,1,1,p)!=1) return false;
   if(CopyBuffer(hADX, 2,1,1,m)!=1) return false;
   if(CopyBuffer(hATR, 0,1,1,v)!=1) return false;
   fast=f[0]; slow=s[0]; adx=a[0]; plusDI=p[0]; minusDI=m[0]; atr=v[0];
   return (atr>0.0 && MathIsValidNumber(atr));
}

// Broker-specified minimum stop/freeze distance in price units.
double MinimumStopGap()
{
   long st=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   long fr=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_FREEZE_LEVEL);
   return (double)(MathMax(st,fr)+1)*g_point;
}

bool BuildStops(const ENUM_ORDER_TYPE side,const MqlTick &tick,const double atr,
                double &entry,double &sl,double &tp)
{
   double minGap=MinimumStopGap();
   if(side==ORDER_TYPE_BUY)
   {
      entry=tick.ask;
      sl=PriceOnTick(MathMin(entry-InpSL_ATR*atr,tick.bid-minGap),false);
      if(sl<=0.0 || sl>=tick.bid-minGap+g_point*.1) return false;
      tp=PriceOnTick(MathMax(entry+InpRewardRisk*(entry-sl),tick.bid+minGap),true);
      return (tp>tick.bid+minGap-g_point*.1);
   }
   entry=tick.bid;
   sl=PriceOnTick(MathMax(entry+InpSL_ATR*atr,tick.ask+minGap),true);
   if(sl<=tick.ask+minGap-g_point*.1) return false;
   tp=PriceOnTick(MathMin(entry-InpRewardRisk*(sl-entry),tick.ask-minGap),false);
   return (tp>0.0 && tp<tick.ask-minGap+g_point*.1);
}

double CalculateVolume(const ENUM_ORDER_TYPE side,const double entry,const double stop)
{
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq<=0.0) return 0.0;
   double pl=0.0;
   if(!OrderCalcProfit(side,_Symbol,1.0,entry,stop,pl) || pl>=0.0) return 0.0;
   double lossPerLot=-pl;
   if(lossPerLot<=0.0) return 0.0;
   double lots=(eq*InpRiskPct/100.0)/lossPerLot;

   // Full-notional exposure cap is distinct from broker's leveraged margin requirement.
   double nominal=NominalValueOneLot(entry);
   if(nominal<=0.0) return 0.0;
   lots=MathMin(lots,(eq*InpMaxNotionalPct/100.0)/nominal);

   double margin=0.0;
   if(InpMaxMarginUsePct>0.0 && OrderCalcMargin(side,_Symbol,1.0,entry,margin) && margin>0.0)
      lots=MathMin(lots,(eq*InpMaxMarginUsePct/100.0)/margin);
   return FloorVolume(lots);
}

// Trailing only ONCE PER NEW SIGNAL BAR, instead of every real tick.
void ManageTrailingOnBar(const double atr,const MqlTick &tick)
{
   if(!HasOwnPosition() || atr<=0.0) return;
   long side=PositionGetInteger(POSITION_TYPE);
   double entry=PositionGetDouble(POSITION_PRICE_OPEN);
   double oldSL=PositionGetDouble(POSITION_SL);
   double tp=PositionGetDouble(POSITION_TP);
   double gap=MinimumStopGap();
   double step=g_tickSize*InpTrailMinStepTicks;
   double newSL=0.0;
   if(side==POSITION_TYPE_BUY)
   {
      if(tick.bid-entry<InpTrailStartATR*atr) return;
      newSL=PriceOnTick(tick.bid-InpTrailATR*atr,false);
      if(newSL<=0.0 || newSL>tick.bid-gap || (oldSL>0.0 && newSL<oldSL+step)) return;
   }
   else if(side==POSITION_TYPE_SELL)
   {
      if(entry-tick.ask<InpTrailStartATR*atr) return;
      newSL=PriceOnTick(tick.ask+InpTrailATR*atr,true);
      if(newSL<tick.ask+gap || (oldSL>0.0 && newSL>oldSL-step)) return;
   }
   else return;
   g_trailRequests++;
   if(!trade.PositionModify(_Symbol,newSL,tp))
      PrintFormat("IGEA V2 trail rejected: %u %s",trade.ResultRetcode(),trade.ResultRetcodeDescription());
}

void EvaluateOnBar()
{
   g_bars++;
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0) return;

   double fast,slow,adx,plusDI,minusDI,atr;
   if(!ReadIndicators(fast,slow,adx,plusDI,minusDI,atr)) return;

   // Stop management still works when new entries are locked.
   if(!g_hardLocked && !g_monthLocked) ManageTrailingOnBar(atr,tick);
   if(g_hardLocked || g_monthLocked || HasOwnPosition() || !EntrySpacingOK()) return;
   if(tick.ask-tick.bid>atr*InpMaxSpreadATRFrac) return;

   const int need=InpBreakoutLookback+2;
   MqlRates rates[];
   ArraySetAsSeries(rates,true);
   if(CopyRates(_Symbol,InpSignalTF,0,need,rates)!=need) return;
   double hi=rates[2].high, lo=rates[2].low;
   for(int i=3;i<need;i++)
   {
      hi=MathMax(hi,rates[i].high);
      lo=MathMin(lo,rates[i].low);
   }
   double close1=rates[1].close;
   bool wantBuy =(fast>slow && close1>fast && adx>=InpMinADX && plusDI>minusDI && close1>hi);
   bool wantSell=(fast<slow && close1<fast && adx>=InpMinADX && minusDI>plusDI && close1<lo);
   if(!wantBuy && !wantSell) return;

   ENUM_ORDER_TYPE order=(wantBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   double entry,sl,tp;
   if(!BuildStops(order,tick,atr,entry,sl,tp)) return;
   double lots=CalculateVolume(order,entry,sl);
   if(lots<=0.0) return;
   bool submitted=trade.PositionOpen(_Symbol,order,lots,entry,sl,tp,(wantBuy?"IGEA2-long":"IGEA2-short"));
   uint code=trade.ResultRetcode();
   if(submitted && (code==TRADE_RETCODE_DONE || code==TRADE_RETCODE_PLACED || trade.ResultDeal()>0))
   {
      g_lastEntryBar=g_lastBar;
      g_entries++;
   }
   else
      PrintFormat("IGEA V2 entry rejected: %u %s",code,trade.ResultRetcodeDescription());
}

int OnInit()
{
   if(!MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_OPTIMIZATION))
   {
      Print("IGEA V2 is strictly BACKTEST ONLY, live-chart initialization refused.");
      return INIT_FAILED;
   }
   if(InpFastEMA<2 || InpSlowEMA<=InpFastEMA || InpATRPeriod<2 || InpADXPeriod<2 ||
      InpBreakoutLookback<5 || InpRiskPct<=0.0 || InpRiskPct>2.0 ||
      InpSL_ATR<=0.0 || InpRewardRisk<=0.0 || InpMaxNotionalPct<=0.0 || InpMaxNotionalPct>100.0 ||
      InpHardMaxEquityDDPct<=0.0 || InpHardMaxEquityDDPct>30.0 ||
      InpRiskCheckSeconds<0 || InpTrailMinStepTicks<1 || InpMinBarsBetweenEntries<0 ||
      InpTrailATR<=0.0 || InpTrailStartATR<0.0 || InpMaxSpreadATRFrac<=0.0)
      return INIT_PARAMETERS_INCORRECT;

   g_signalSeconds=PeriodSeconds(InpSignalTF);
   g_point=SymbolInfoDouble(_Symbol,SYMBOL_POINT);
   g_tickSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   g_digits=(int)SymbolInfoInteger(_Symbol,SYMBOL_DIGITS);
   if(g_signalSeconds<=0 || g_point<=0.0 || g_tickSize<=0.0) return INIT_FAILED;

   hFast=iMA(_Symbol,InpSignalTF,InpFastEMA,0,MODE_EMA,PRICE_CLOSE);
   hSlow=iMA(_Symbol,InpSignalTF,InpSlowEMA,0,MODE_EMA,PRICE_CLOSE);
   hADX=iADX(_Symbol,InpSignalTF,InpADXPeriod);
   hATR=iATR(_Symbol,InpSignalTF,InpATRPeriod);
   if(hFast==INVALID_HANDLE || hSlow==INVALID_HANDLE || hADX==INVALID_HANDLE || hATR==INVALID_HANDLE)
      return INIT_FAILED;

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviationPoints);
   trade.SetAsyncMode(false);
   trade.SetTypeFillingBySymbol(_Symbol);

   g_startedMs=GetTickCount64();
   g_peakEquity=AccountInfoDouble(ACCOUNT_EQUITY);
   g_monthStartEquity=g_peakEquity;
   g_monthKey=MonthKey(TimeCurrent());
   if(!MQLInfoInteger(MQL_OPTIMIZATION))
      PrintFormat("IGEA V2 started: symbol=%s TF=%d risk_interval=%d seconds. No-leverage nominal cap=%.1f%% equity.",
                  _Symbol,(int)InpSignalTF,InpRiskCheckSeconds,InpMaxNotionalPct);
   return INIT_SUCCEEDED;
}

void OnTick()
{
   g_ticks++;
   const datetime now=TimeCurrent();

   // Fast-path: avoid iTime(), indicators, CopyRates() and trading APIs on most ticks.
   bool newBar=false;
   if(g_lastBar==0 || now>=g_nextBarCheck)
   {
      datetime bar=(datetime)SeriesInfoInteger(_Symbol,InpSignalTF,SERIES_LASTBAR_DATE);
      if(bar>0 && bar!=g_lastBar)
      {
         g_lastBar=bar;
         g_nextBarCheck=bar+g_signalSeconds;
         newBar=true;
      }
      else
         g_nextBarCheck=now+10; // retry if a series hasn't synchronized yet
   }

   // On-tick risk mode is possible (0), but hourly signals + 60s checks are much faster.
   // A sampled lock is NOT an instantaneous guarantee of maximum drawdown.
   if(newBar || InpRiskCheckSeconds==0 || now>=g_nextRiskCheck)
   {
      UpdateRiskLocks(now);
      g_nextRiskCheck=now+InpRiskCheckSeconds;
   }
   if(g_hardLocked) return;
   if(newBar) EvaluateOnBar();
}

void OnDeinit(const int reason)
{
   if(hFast!=INVALID_HANDLE) IndicatorRelease(hFast);
   if(hSlow!=INVALID_HANDLE) IndicatorRelease(hSlow);
   if(hADX!=INVALID_HANDLE)  IndicatorRelease(hADX);
   if(hATR!=INVALID_HANDLE)  IndicatorRelease(hATR);
   if(g_startedMs>0 && !MQLInfoInteger(MQL_OPTIMIZATION))
   {
      ulong elapsed=GetTickCount64()-g_startedMs;
      PrintFormat("IGEA_V2_METRIC symbol=%s elapsed_ea_ms=%I64u tick_calls=%I64u signal_bars=%I64u risk_checks=%I64u trail_requests=%I64u entries=%I64u reason=%d",
                  _Symbol,elapsed,g_ticks,g_bars,g_riskChecks,g_trailRequests,g_entries,reason);
      Print("IGEA V2: elapsed_ea_ms excludes initial tick history download and tester synchronization; measure end-to-end by wall clock.");
   }
}

double OnTester()
{
   double dd=TesterStatistics(STAT_EQUITY_DDREL_PERCENT);
   double pf=TesterStatistics(STAT_PROFIT_FACTOR);
   double profit=TesterStatistics(STAT_PROFIT);
   double initial=TesterStatistics(STAT_INITIAL_DEPOSIT);
   double trades=TesterStatistics(STAT_TRADES);
   if(!MathIsValidNumber(dd) || !MathIsValidNumber(pf) || !MathIsValidNumber(profit) ||
      initial<=0.0 || trades<InpMinTradesForTesterScore || profit<=0.0 || pf<1.05 ||
      dd>InpHardMaxEquityDDPct)
      return -1000000.0-MathMax(0.0,dd);
   return (100.0*profit/initial)*MathMin(5.0,pf)*MathLog(1.0+trades)/(1.0+dd/10.0);
}
